#!/bin/sh
# Build an offline debug APK for the dense v5 storage benchmark. No install or device commands.
set -eu
cd "$(dirname "$0")"
sdk=${ANDROID_HOME:-"$HOME/Library/Android/sdk"}
export ANDROID_NDK_HOME=${ANDROID_NDK_HOME:-"$sdk/ndk/30.0.16248370"}
export JAVA_HOME=${JAVA_HOME:-$(/usr/libexec/java_home)}
tools="$sdk/build-tools/36.0.0"
ndk="$ANDROID_NDK_HOME/toolchains/llvm/prebuilt/darwin-x86_64/bin"
platform="$sdk/platforms/android-36/android.jar"
dest="$PWD/.blood/device"
mkdir -p "$dest"
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
lib="$work/lib/arm64-v8a"
mkdir -p "$lib" "$work/classes"
blood build storageprobe.android_dense_step --release --emit cdylib --emit-header "$work/storage.h" \
    --target aarch64-linux-android -o "$lib/libbloodstorage.so"
"$ndk/aarch64-linux-android28-clang" -shared -fPIC -O2 -Wall -Werror -I"$work" android/check.c \
    -L"$lib" -lbloodstorage -Wl,-z,defs,-z,max-page-size=16384 -o "$lib/libstoragecheck.so"
for so in "$lib/libbloodstorage.so" "$lib/libstoragecheck.so"; do
    "$ndk/llvm-readelf" -lW "$so" > "$work/loads.txt"
    awk '$1 == "LOAD" { count++; if ($NF != "0x4000") exit 1 } END { if (!count) exit 1 }' \
        "$work/loads.txt" || { echo "error: LOAD segments not aligned to 16 KiB in $so" >&2; exit 1; }
done
"$JAVA_HOME/bin/javac" --release 11 -encoding UTF-8 -classpath "$platform" -d "$work/classes" android/Check.java
"$tools/d8" --min-api 28 --lib "$platform" --output "$work" "$work/classes/org/vehicoule/storagecheck/Check.class"
"$tools/aapt2" link -I "$platform" --manifest android/AndroidManifest.xml --min-sdk-version 28 \
    --target-sdk-version 36 --version-code 1 --version-name 1.0 -o "$work/base.apk"
(cd "$work" && zip -q -0 base.apk classes.dex lib/arm64-v8a/*.so)
"$tools/zipalign" -P 16 4 "$work/base.apk" "$work/aligned.apk"
"$tools/apksigner" sign --ks "$HOME/.android/debug.keystore" --ks-pass pass:android --key-pass pass:android \
    --out "$work/storage.apk" "$work/aligned.apk"
"$tools/apksigner" verify "$work/storage.apk"
"$tools/zipalign" -c -P 16 4 "$work/storage.apk"
cp "$work/storage.apk" "$dest/storage.apk"
echo "$dest/storage.apk"
