#!/bin/sh
# Build an offline debug APK. No install or device commands.
set -eu
cd "$(dirname "$0")"
sdk=${ANDROID_HOME:-"$HOME/Library/Android/sdk"}
export JAVA_HOME=${JAVA_HOME:-$(/usr/libexec/java_home)}
tools="$sdk/build-tools/36.0.0"
platform="$sdk/platforms/android-36/android.jar"
dest="$PWD/.blood/device"
mkdir -p "$dest"
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
export ANDROID_NDK_HOME=${ANDROID_NDK_HOME:-"$sdk/ndk/30.0.16248370"}
ndk="$ANDROID_NDK_HOME/toolchains/llvm/prebuilt/darwin-x86_64/bin"
lib="$work/lib/arm64-v8a"
mkdir -p "$work/classes" "$lib"
blood build mediaprobe.android_resume --emit cdylib --emit-header "$work/media.h" \
    --target aarch64-linux-android -o "$lib/libmediaresume.so"
"$ndk/aarch64-linux-android30-clang" -shared -fPIC -Wall -Werror -I"$work" android/check.c \
    -L"$lib" -lmediaresume -Wl,-z,defs,-z,max-page-size=16384 -o "$lib/libmediacheck.so"
"$JAVA_HOME/bin/javac" --release 11 -encoding UTF-8 -classpath "$platform" -d "$work/classes" android/Check.java android/BookCheck.java android/AudioCheck.java android/VideoCheck.java android/OfflineCopy.java android/FocusAudioCheck.java android/LocalFileRelinkCheck.java android/ReadWhileListeningCheck.java android/QueueRestoreCheck.java android/VideoTracksCheck.java android/DownloadFallbackCheck.java android/DecoderDeadlineCheck.java android/QueueMediaSessionCheck.java android/AlbumRefreshCheck.java android/ProbeDocumentsProvider.java android/SafUriGrantCheck.java android/ChapterEpisodeCheck.java
"$tools/d8" --min-api 30 --lib "$platform" --output "$work" "$work/classes/org/vehicoule/mediacheck/"*.class
"$tools/aapt2" link -I "$platform" --manifest android/AndroidManifest.xml --min-sdk-version 30 \
    --target-sdk-version 36 --version-code 1 --version-name 1.0 -o "$work/base.apk"
(cd "$work" && zip -q -0 base.apk classes.dex lib/arm64-v8a/*.so)
"$tools/zipalign" -P 16 4 "$work/base.apk" "$work/aligned.apk"
"$tools/apksigner" sign --ks "$HOME/.android/debug.keystore" --ks-pass pass:android --key-pass pass:android \
    --out "$work/media.apk" "$work/aligned.apk"
"$tools/apksigner" verify "$work/media.apk"
"$tools/zipalign" -c -P 16 4 "$work/media.apk"
cp "$work/media.apk" "$dest/media.apk"
echo "$dest/media.apk"
