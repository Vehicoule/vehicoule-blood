# Dart SDK package

The [SDK](../../sdk/pubspec.yaml) is a private Dart package. The bridge, owner,
lifecycle, shell path and provider implementations live under [lib/src](../../sdk/lib/src/).
The public facade exports these types. Standalone probe scripts keep their old
relative imports through compatibility exports.

## Flutter checkout

Keep `vehicoule` and `vehicoule-blood` side by side. From
`vehicoule/apps/flutter`, run `flutter pub get --offline` with the cached toolchain
and dependencies. The lockfile uses the relative path
`../../../vehicoule-blood/sdk`. A standalone Flutter checkout now needs a matching
SDK checkout before dependency resolution, including on CI.

Flutter's existing adapter paths each re-export one public package library.
Edit the implementation in the SDK. No generation step is needed. Avoid mixing
file and package imports in a process, as Dart uses library URIs for type identity.

## Verification

Run `sh sdk/check_bridge_sync.sh` to validate all five exports and their resolved
source files using Flutter's actual package configuration. The check is read-only.
Run `sh tools/bench/sdk_package/validate.sh` for offline SDK tests and
`sh sdk/acceptance.sh` for the native macOS build and cold restart journey.
