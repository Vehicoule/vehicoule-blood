#!/bin/sh
set -eu
cd "$(dirname "$0")"
shell=${VEHICOULE_FLUTTER:-"../../../vehicoule/apps/flutter"}
case "${1:-}" in android|macos) platform=$1 ;; *) echo "usage: $0 android|macos" >&2; exit 2 ;; esac
project=bloodprobe
acceptance=false
if [ "${2:-}" = --acceptance ]; then
    project=bloodcheck
    acceptance=true
fi
scratch=$(mktemp -d)
trap 'rm -rf "$scratch"' EXIT
# Mirror the sibling SDK layout used by Flutter's locked path dependency.
out="$scratch/vehicoule/apps"
mkdir -p "$out" "$scratch/vehicoule-blood"
ln -s "$(cd ../../sdk && pwd -P)" "$scratch/vehicoule-blood/sdk"
flutter create --no-pub --platforms="$platform" --org org.vehicoule --project-name "$project" "$out/app"
cp -R "$shell/lib" "$shell/fonts" "$shell/pubspec.yaml" "$shell/pubspec.lock" "$out/app/"
cp ../../sdk/lib/src/shell_path.dart ../../sdk/lib/src/client.dart ../../sdk/lib/src/lifecycle.dart ../../sdk/lib/src/owner.dart ../../sdk/lib/src/wire.dart "$out/app/lib/"
cp flutter/acceptance.dart.in "$out/app/lib/acceptance.dart"
cp flutter/shell.dart.in "$out/app/lib/blood_probe.dart"
dest="$PWD/.blood/shell"
mkdir -p "$dest"
(cd "$out/app" && flutter pub get --offline --enforce-lockfile)
if [ "$platform" = android ]; then
    sed "s/^package org.vehicoule.bloodprobe/package org.vehicoule.$project/" flutter/MainActivity.kt.in > "$out/app/android/app/src/main/kotlin/org/vehicoule/$project/MainActivity.kt"
    sed "s/^package org.vehicoule.bloodprobe/package org.vehicoule.$project/" flutter/BloodAudioService.kt.in > "$out/app/android/app/src/main/kotlin/org/vehicoule/$project/BloodAudioService.kt"
    manifest="$out/app/android/app/src/main/AndroidManifest.xml"
    awk '
        /^<manifest/ {
            print
            print "    <uses-permission android:name=\"android.permission.FOREGROUND_SERVICE\" />"
            print "    <uses-permission android:name=\"android.permission.FOREGROUND_SERVICE_MEDIA_PLAYBACK\" />"
            print "    <uses-permission android:name=\"android.permission.POST_NOTIFICATIONS\" />"
            next
        }
        /<\/application>/ {
            print "        <service android:name=\".BloodAudioService\" android:exported=\"false\" android:foregroundServiceType=\"mediaPlayback\" />"
            print
            next
        }
        { print }
    ' "$manifest" > "$manifest.injected"
    mv "$manifest.injected" "$manifest"
    sh android.sh "$out/app/android/app/src/main/jniLibs"
    sed -i '' 's/minSdk = flutter.minSdkVersion/minSdk = 28/;s/ndkVersion = flutter.ndkVersion/ndkVersion = "30.0.16248370"/' "$out/app/android/app/build.gradle.kts"
    (cd "$out/app" && flutter build apk --debug --no-pub --target-platform android-arm64 --dart-define=BLOOD_ACCEPTANCE=$acceptance -t lib/blood_probe.dart)
    cp "$out/app/build/app/outputs/flutter-apk/app-debug.apk" "$dest/$project.apk"
    unzip -Z1 "$dest/$project.apk" | grep 'arm64-v8a/libvehicoule'
else
    cp flutter/MainFlutterWindow.swift.in "$out/app/macos/Runner/MainFlutterWindow.swift"
    (cd "$out/app" && flutter build macos --debug --no-pub --dart-define=BLOOD_ACCEPTANCE=$acceptance -t lib/blood_probe.dart)
    app="$out/app/build/macos/Build/Products/Debug/$project.app"
    libs="$app/Contents/Frameworks"
    blood build bridgeprobe.open_session --emit cdylib --emit-header "$out/probe.h" -o "$libs/libvehicoule_blood.dylib"
    install_name_tool -id @loader_path/libvehicoule_blood.dylib "$libs/libvehicoule_blood.dylib"
    cc -dynamiclib -std=c11 -I"$out" async.c "$libs/libvehicoule_blood.dylib" -o "$libs/libvehicoule_owner.dylib"
    codesign --force --deep --sign - --preserve-metadata=entitlements "$app"
    ditto "$app" "$dest/$project.app"
fi
