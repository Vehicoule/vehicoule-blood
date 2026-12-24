# Flutter client

The product Flutter client for Android and macOS. Since [D66](../../docs/DECISIONS.md#d66) it lives
in this repository under `apps/flutter` and consumes the Blood core through API v1 and the Dart SDK.
The former `vehicoule` repository remains the legacy Rust/Compose reference.

See the [Flutter build and SDK pipeline](../../docs/core/flutter-build.md) for native libraries,
paths and probe acceptance, and [current status](../../docs/STATUS.md) for verified behaviour and
open device gaps.

## Build and test

Build the native SDK from the repository root first (outputs are git-ignored):

```sh
sh sdk/build.sh macos    # or android, or all
```

From `apps/flutter`:

```sh
flutter pub get --enforce-lockfile
dart format --output=none --set-exit-if-changed lib test pigeons
flutter analyze --no-pub
flutter test --no-pub
python3 test/localization_audit_test.py
python3 -m unittest discover -s test/bench -p '*_test.py'
```

Localization is English and French. `flutter test` runs offline against synthetic channels and
fixtures; tests needing real native dylibs skip unless the SDK is built (set `REQUIRE_BLOOD_SDK=1`
to fail instead of skipping in native acceptance).

## Platform builds

macOS debug build with staged Blood frameworks:

```sh
flutter build macos --debug --no-pub
sh tool/stage_blood_sdk.sh macos Debug
```

ARM64 Blood Android APK (uses `sdk/dist/android-arm64`, `VEHICOULE_HOST=blood` and the debug signing
config for release builds):

```sh
sh tool/stage_blood_sdk.sh android-apk release
```

Android builds require SDK platform 37.1, Build-Tools 37.0.0 and NDK 30.0.16248370. Run the app's
JVM unit tests from `apps/flutter/android`:

```sh
./gradlew -Ptarget-platform=android-arm64 :app:testDebugUnitTest --no-daemon
```

After changing the playback schema, regenerate the Dart Pigeon models from `apps/flutter`
(the Blood host uses direct method/event channels; no Kotlin Pigeon binding is generated):

```sh
flutter pub run pigeon --input pigeons/playback.dart
dart format lib/playback.g.dart
```

Local files, local folder imports, provider downloads and word-level lyrics are wired through the
Blood host (`lib/blood/blood_host.dart`). Platform pickers, audio and file channels stay in the
macOS/Android native targets and never expose paths, URIs, URLs or bookmarks to Dart. Android is
Blood-only: the legacy Pigeon playback bridges and `org.vehicoule` Kotlin host module live only in
the `vehicoule` reference repository; Pigeon generates the Dart UI model bindings only.
