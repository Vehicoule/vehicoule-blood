#!/bin/sh
# Build and verify the signed rendercheck NativeActivity APK.
set -eu
CDPATH= cd "$(dirname "$0")/.."
fail() { echo "build.sh: error: $*" >&2; exit 1; }

SDK="${ANDROID_HOME:-$HOME/Library/Android/sdk}"
BUILD_TOOLS=36.0.0; PLATFORM=android-36; NDK_VERSION=30.0.16248370
BT="$SDK/build-tools/$BUILD_TOOLS"
PLATFORM_DIR="$SDK/platforms/$PLATFORM"
NDK="$SDK/ndk/$NDK_VERSION"
[ -d "$SDK" ] || fail "Android SDK not found at $SDK (set ANDROID_HOME)"
[ -f "$PLATFORM_DIR/android.jar" ] || fail "platform $PLATFORM not installed"
[ "$(uname -s)" = Darwin ] || fail "unsupported host OS: $(uname -s)"
NDK_LLVM="$NDK/toolchains/llvm/prebuilt/darwin-x86_64"
NDK_CC="$NDK_LLVM/bin/aarch64-linux-android28-clang"; LLVM_NM="$NDK_LLVM/bin/llvm-nm"
for x in "$BT/aapt2" "$BT/zipalign" "$BT/apksigner" "$NDK_CC" "$LLVM_NM" android/cc; do
    [ -x "$x" ] || fail "required executable not found: $x"
done
JAVA_HOME="${JAVA_HOME:-/Applications/Android Studio.app/Contents/jbr/Contents/Home}"
if [ -x "$JAVA_HOME/bin/keytool" ]; then
    KEYTOOL="$JAVA_HOME/bin/keytool"; export JAVA_HOME
else
    KEYTOOL=$(command -v keytool) || fail "keytool not found (set JAVA_HOME)"
fi
for x in blood zip unzip; do command -v "$x" >/dev/null 2>&1 || fail "$x not found on PATH"; done
for x in ../../package.lock android/AndroidManifest.xml; do [ -f "$x" ] || fail "required file not found: $x"; done

lock_hash() {
    awk -v want="$1" '$1 == "name:" { n=$2; gsub(/"/, "", n) }
        $1 == "hash:" && n == want && $2 ~ /^"blake3:/ { h=$2; sub(/^"blake3:/, "", h); sub(/"$/, "", h); print h; exit }' ../../package.lock
}
UI_HASH=$(lock_hash ui); UI_ANDROID_HASH=$(lock_hash ui.android)
[ -n "$UI_HASH" ] && [ -n "$UI_ANDROID_HASH" ] || fail "package.lock lacks ui or ui.android"
UI_PKG="$PWD/../../.blood/pkgs/$UI_HASH"; UI_ANDROID_PKG="$PWD/../../.blood/pkgs/$UI_ANDROID_HASH"
for x in "$UI_PKG" "$UI_ANDROID_PKG"; do [ -d "$x" ] || fail "pinned package not fetched at $x"; done
[ -f "$UI_ANDROID_PKG/AndroidApp.h" ] || fail "AndroidApp.h missing in pinned ui.android package"

BASE="$PWD/.blood/android"
export PROBE_VIDEO=0
case "${1:-}" in
    "") OUT="$BASE" ;;
    --access) OUT="$BASE/access" ;;
    --textures) OUT="$BASE/texture" ;;
    --video)
        OUT="$BASE/video"
        mkdir -p "$OUT/assets"
        sh fixture.sh "$OUT/assets/sea.mp4"
        export PROBE_VIDEO=1 ;;
    *) fail "unexpected argument: $1" ;;
esac
SO="$OUT/lib/arm64-v8a/libprobe.so"
export OUT NDK_CC
mkdir -p "$OUT/include/android/host" "$OUT/host" "$OUT/lib/arm64-v8a"
for header in ui_clips.h ui_icons.h ui_host_abi.h ui_host_abi_gen.h mac; do
    rm -f "$OUT/include/$header"
    ln -s "$UI_PKG/$header" "$OUT/include/$header"
done
for unit in native_activity vulkan_android vulkan_text_android text_android text_atlas_android bootstrap_android; do
    "$NDK_CC" -std=c23 -Wall -Wextra -Werror -fPIC -O2 -fvisibility=hidden -c \
        -I "$OUT/include/android/host" "$UI_ANDROID_PKG/host/$unit.c" -o "$OUT/host/$unit.o"
done
if [ -n "${1:-}" ]; then
    export UI_ANDROID_PKG
    GLSLC="$NDK/shader-tools/darwin-x86_64/glslc" sh android/texture/prepare.sh
fi
MANIFEST=android/AndroidManifest.xml
if [ "${1:-}" = --access ]; then
    export BT PLATFORM_DIR JAVA_HOME
    sh android/access/prepare.sh
    MANIFEST="$OUT/AndroidManifest.xml"
fi
# The compiler cache does not include the extra NDK objects linked by android/cc.
rm -f "$SO"
BLOOD_CC="$PWD/android/cc" blood build rendercheck --target aarch64-linux-android \
    --emit cdylib --emit-header "$OUT/frame.h" -o "$SO"
[ -f "$SO" ] || fail "blood build produced no $SO"
symbols=$("$LLVM_NM" -D --defined-only "$SO")
printf '%s\n' "$symbols" | grep -Eq '[[:space:]]T[[:space:]]ANativeActivity_onCreate$' ||
    fail "ANativeActivity_onCreate is not a dynamic export of libprobe.so"
expected=$(awk '/^(uint64_t|uint32_t|int32_t|bool|const char) / {
    if (match($0, /blood_[a-z_0-9]+/)) print substr($0, RSTART, RLENGTH)
}' "$UI_ANDROID_PKG/AndroidApp.h" | sort -u)
[ -n "$expected" ] || fail "no blood_* prototypes found in AndroidApp.h"
exported=$(printf '%s\n' "$symbols" | awk '{print $3}')
printf '%s\n' "$expected" | while IFS= read -r sym; do
    printf '%s\n' "$exported" | grep -qx "$sym" ||
        fail "AndroidApp.h prototype $sym is not exported by libprobe.so"
done
printf '%s\n' '#include "AndroidApp.h"' '#include "frame.h"' 'extern uint64_t vehicoule_texels(uint32_t, uint8_t *, size_t);' 'int main(void) { return 0; }' > "$OUT/abi_check.c"
"$NDK_CC" -std=c23 -Wall -Wextra -Werror -fsyntax-only \
    -I "$UI_ANDROID_PKG" -I "$OUT" "$OUT/abi_check.c" ||
    fail "generated frame.h disagrees with AndroidApp.h"

UNSIGNED="$OUT/rendercheck-unsigned.apk"; ALIGNED="$OUT/rendercheck-aligned.apk"; APK="$OUT/rendercheck.apk"
# Remove only known outputs; every packaging stage must create a fresh nonempty file.
rm -f "$UNSIGNED" "$ALIGNED" "$APK"
"$BT/aapt2" link -o "$UNSIGNED" -I "$PLATFORM_DIR/android.jar" \
    --manifest "$MANIFEST" --min-sdk-version 28 --target-sdk-version 36 \
    --version-code 1 --version-name 1.0
[ -s "$UNSIGNED" ] || fail "aapt2 produced no fresh unsigned APK"
(cd "$OUT" && zip -X -0 "$UNSIGNED" lib/arm64-v8a/libprobe.so)
if [ "${1:-}" = --access ]; then
    (cd "$OUT" && zip -X -0 "$UNSIGNED" classes.dex)
fi
if [ "$PROBE_VIDEO" = 1 ]; then
    (cd "$OUT" && zip -X -0 "$UNSIGNED" assets/sea.mp4)
fi
[ -s "$UNSIGNED" ] || fail "zip produced no fresh unsigned APK"
"$BT/zipalign" -f -P 16 4 "$UNSIGNED" "$ALIGNED"
[ -s "$ALIGNED" ] || fail "zipalign produced no fresh aligned APK"
KEYSTORE="$BASE/debug.keystore"
if [ ! -f "$KEYSTORE" ]; then
    "$KEYTOOL" -genkeypair -keystore "$KEYSTORE" -storepass android -keypass android \
        -alias androiddebugkey -dname "CN=Android Debug,O=Android,C=US" \
        -keyalg RSA -keysize 2048 -validity 10000
fi
"$BT/apksigner" sign --ks "$KEYSTORE" --ks-pass pass:android --key-pass pass:android \
    --out "$APK" "$ALIGNED"
[ -s "$APK" ] || fail "apksigner produced no fresh APK"
"$BT/apksigner" verify "$APK" || fail "apksigner verify failed for $APK"
"$BT/zipalign" -c -P 16 4 "$APK" || fail "zipalign check failed for $APK"
unzip -l "$APK" | grep -q 'lib/arm64-v8a/libprobe.so' || fail "lib/arm64-v8a/libprobe.so missing from $APK"
echo "build.sh: ok: $APK"
