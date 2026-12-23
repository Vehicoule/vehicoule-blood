#!/bin/sh
# Build an offline debug APK. No install or device commands.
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
sh android.sh "$lib/libprovider_host_probe.so"
"$ndk/llvm-strip" --strip-debug "$lib/libprovider_host_probe.so"
blood build providerprobe.android_check --emit cdylib --emit-header "$work/probe.h" \
    --target aarch64-linux-android -o "$lib/libbloodproviders.so"
"$ndk/aarch64-linux-android28-clang" -shared -fPIC -Wall -Werror -I"$work" device/check.c \
    -L"$lib" -lbloodproviders -Wl,-z,defs,-z,max-page-size=16384 -o "$lib/libprovidercheck.so"
"$JAVA_HOME/bin/javac" --release 11 -classpath "$platform" -d "$work/classes" device/Check.java
"$tools/d8" --min-api 28 --lib "$platform" --output "$work" "$work/classes/org/vehicoule/providercheck/Check.class"
"$tools/aapt2" link -I "$platform" --manifest device/AndroidManifest.xml --min-sdk-version 28 \
    --target-sdk-version 36 --version-code 1 --version-name 1.0 -o "$work/base.apk"
(cd "$work" && zip -q -0 base.apk classes.dex lib/arm64-v8a/*.so)
"$tools/zipalign" -P 16 4 "$work/base.apk" "$work/aligned.apk"
"$tools/apksigner" sign --ks "$HOME/.android/debug.keystore" --ks-pass pass:android --key-pass pass:android \
    --out "$work/provider.apk" "$work/aligned.apk"
"$tools/apksigner" verify "$work/provider.apk"
"$tools/zipalign" -c -P 16 4 "$work/provider.apk"
cp "$work/provider.apk" "$dest/provider.apk"
echo "$dest/provider.apk"
