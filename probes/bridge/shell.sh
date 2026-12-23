#!/bin/sh
set -eu
cd "$(dirname "$0")"
shell=${VEHICOULE_FLUTTER:-"../../../vehicoule/apps/flutter"}
case "${1:-}" in android|macos) platform=$1 ;; *) echo "usage: $0 android|macos" >&2; exit 2 ;; esac
out=$(mktemp -d)
trap 'rm -rf "$out"' EXIT
flutter create --no-pub --platforms="$platform" --org org.vehicoule --project-name bloodprobe "$out/app"
cp -R "$shell/lib" "$shell/fonts" "$shell/pubspec.yaml" "$shell/pubspec.lock" "$out/app/"
cp shell_path.dart client.dart lifecycle.dart owner.dart wire.dart "$out/app/lib/"
cp flutter/shell.dart.in "$out/app/lib/blood_probe.dart"
dest="$PWD/.blood/shell"
mkdir -p "$dest"
(cd "$out/app" && flutter pub get --offline --enforce-lockfile)
if [ "$platform" = android ]; then
    cp flutter/MainActivity.kt.in "$out/app/android/app/src/main/kotlin/org/vehicoule/bloodprobe/MainActivity.kt"
    sh android.sh "$out/app/android/app/src/main/jniLibs"
    sed -i '' 's/minSdk = flutter.minSdkVersion/minSdk = 28/;s/ndkVersion = flutter.ndkVersion/ndkVersion = "30.0.16248370"/' "$out/app/android/app/build.gradle.kts"
    (cd "$out/app" && flutter build apk --debug --no-pub --target-platform android-arm64 -t lib/blood_probe.dart)
    cp "$out/app/build/app/outputs/flutter-apk/app-debug.apk" "$dest/bloodprobe.apk"
    unzip -Z1 "$dest/bloodprobe.apk" | grep 'arm64-v8a/libvehicoule'
else
    (cd "$out/app" && flutter build macos --debug --no-pub -t lib/blood_probe.dart)
    app="$out/app/build/macos/Build/Products/Debug/bloodprobe.app"
    libs="$app/Contents/Frameworks"
    blood build bridgeprobe.open_session --emit cdylib --emit-header "$out/probe.h" -o "$libs/libvehicoule_blood.dylib"
    install_name_tool -id @loader_path/libvehicoule_blood.dylib "$libs/libvehicoule_blood.dylib"
    cc -dynamiclib -std=c11 -I"$out" async.c "$libs/libvehicoule_blood.dylib" -o "$libs/libvehicoule_owner.dylib"
    codesign --force --deep --sign - --preserve-metadata=entitlements "$app"
    ditto "$app" "$dest/bloodprobe.app"
fi
