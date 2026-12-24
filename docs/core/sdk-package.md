# Single-Source Dart SDK Package

Design and prototype for consuming the Vehicoule Blood Dart bindings from
Flutter as a proper package dependency, eliminating the file-copy
synchronization pattern that currently links the two checkouts.

## Background

### Current state: file-copy "single source"

The Dart bindings for the Blood engine live in two locations in this
repository:

| Source file | Lines | Role |
| --- | --- | --- |
| `probes/bridge/wire.dart` | 788 | API v1 wire format decoder (pure Dart) |
| `probes/bridge/client.dart` | 3,395 | Typed `BridgeClient` for API v1 operations |
| `probes/bridge/owner.dart` | 301 | `WireOwner` — native session owner via FFI |
| `probes/bridge/lifecycle.dart` | 357 | `ShellLifecycle` — serialized host transitions |
| `probes/bridge/shell_path.dart` | 207 | Checkpoint path validator (`dart:io`) |
| `sdk/provider_client.dart` | 1,757 | `ProviderHost` — `vcp_*` FFI bindings |
| `sdk/vehicoule_blood_sdk.dart` | 110 | Facade coordinating owner + client + providers |

The Flutter app at `../vehicoule/apps/flutter/lib/blood/` holds **copies**
of five of these files under different names:

| Repo source | Flutter copy | Sync check? |
| --- | --- | --- |
| `probes/bridge/wire.dart` | `blood_wire.dart` | `sdk/check_bridge_sync.sh` |
| `probes/bridge/client.dart` | `blood_client.dart` | `sdk/check_bridge_sync.sh` |
| `probes/bridge/owner.dart` | `blood_owner.dart` | `sdk/check_bridge_sync.sh` |
| `probes/bridge/shell_path.dart` | `blood_shell_path.dart` | `sdk/check_bridge_sync.sh` |
| `sdk/provider_client.dart` | `blood_provider_client.dart` | `sdk/check_bridge_sync.sh` |

The native acceptance gate runs `sh sdk/check_bridge_sync.sh` across all five files.
Edit canonical sources first, then regenerate the standalone Flutter copies with
`sh sdk/check_bridge_sync.sh --write`. The generator rewrites the wire import and
formats each file for the Flutter checkout. A path package remains a prototype
until standalone builds have a dependency source independent of sibling folders.

### Problem statement

1. **No package boundary.** There is no `pubspec.yaml` for the SDK. Flutter
   cannot declare a dependency; it can only copy files.
2. **Two checkouts.** Changes require regeneration and coordinated commits in
   both repositories. The acceptance gate detects missing updates.
3. **Facade is not portable.** `sdk/vehicoule_blood_sdk.dart` imports
   `../probes/bridge/` via relative paths, so it only works inside this
   repository.
4. **Copy-renamed imports.** The Flutter copies use different file names,
   requiring import rewriting during copy — a manual, error-prone step.

## Design

### Target layout

Turn `sdk/` into a proper Dart package. Move all single-source Dart files
into `sdk/lib/src/`. Leave one-line re-export shims at the original
locations so every existing import path continues to work unchanged.

```
sdk/
├── pubspec.yaml                  # name: vehicoule_blood_sdk
├── lib/
│   ├── vehicoule_blood_sdk.dart  # Facade (imports src/*)
│   └── src/
│       ├── wire.dart
│       ├── client.dart
│       ├── owner.dart
│       ├── lifecycle.dart
│       ├── shell_path.dart
│       └── provider_client.dart
├── build.sh                      # Unchanged
├── acceptance.sh                 # Unchanged
└── check_provider_sync.sh        # Removed after migration

probes/bridge/
├── wire.dart         → export '../../sdk/lib/src/wire.dart';
├── client.dart       → export '../../sdk/lib/src/client.dart';
├── owner.dart        → export '../../sdk/lib/src/owner.dart';
├── lifecycle.dart    → export '../../sdk/lib/src/lifecycle.dart';
├── shell_path.dart   → export '../../sdk/lib/src/shell_path.dart';
└── *_test.dart       # Unchanged — they import the shims

sdk/
├── provider_client.dart       → export 'lib/src/provider_client.dart';
└── vehicoule_blood_sdk.dart   → export 'lib/vehicoule_blood_sdk.dart';
```

Flutter consumption:

```yaml
# ../vehicoule/apps/flutter/pubspec.yaml
dependencies:
  vehicoule_blood_sdk:
    path: ../../vehicoule-blood/sdk
```

```dart
// Before: import 'blood/blood_client.dart';
// After:  import 'package:vehicoule_blood_sdk/vehicoule_blood_sdk.dart';
```

The Flutter app deletes its five copied files. Flutter-specific files
(`blood_host.dart`, `blood_audio_bridge.dart`, `blood_gateways.dart`,
`blood_playback_api.dart`, `blood_search_backend.dart`,
`position_checkpoint.dart`, `queue_context.dart`, `blood_ffi_helpers.dart`)
stay in the Flutter app — they depend on `package:flutter/` and are not
part of the pure-Dart SDK.

### Why shims instead of updating all import sites

The repo has ~15 Dart test files and 5 shell scripts that import bridge
files by relative path. Updating every import site is a larger blast radius
than shims. Shims are one-line files with zero logic; they cannot drift
because they contain no code. Type identity is preserved because Dart
resolves type identity by the declaring library's URI, not the import path
used to reach it — verified by the prototype (see below).

### Key property: relative imports within `lib/src/` are unchanged

All bridge files import each other by bare filename (`client.dart` imports
`wire.dart`; `lifecycle.dart` imports `client.dart`). When all files move
into the same directory (`sdk/lib/src/`), these relative imports resolve
identically. Only the facade (`vehicoule_blood_sdk.dart`) needs its imports
rewritten, from `../probes/bridge/x.dart` to `src/x.dart`.

## Validation results

The prototype at `tools/bench/sdk_package/validate.sh` copies real source
files into a temporary directory, rearranges them into the target layout,
installs shims, and runs six checks. All pass on Dart 3.14.2
(Apple Silicon macOS):

| # | Check | Result |
| --- | --- | --- |
| 1 | `dart analyze` on rearranged `sdk/lib/` | No issues found |
| 2 | `wire_test.dart` through shim (original path) | Passed |
| 3 | `client_test.dart` through shim (original path) | Passed |
| 4 | Simulated Flutter consumer via `package:` import | All public types resolve |
| 5 | Shim vs real-source type identity (`runtimeType`) | Identical |
| 6 | Facade argument validation via `package:` import | Passed |

Run it with:

```sh
sh tools/bench/sdk_package/validate.sh [--keep]
```

## Integration risks

### Risk 1: Shell scripts that copy files by name

`probes/bridge/flutter.sh` (line 11) and `probes/bridge/shell.sh` (line 16)
copy `client.dart owner.dart wire.dart` / `shell_path.dart client.dart
lifecycle.dart owner.dart wire.dart` into temporary Flutter projects. After
migration, these copies would copy the **shims**, not the real sources. The
shims use relative exports (`../../sdk/lib/src/...`) that would break in the
temp project layout.

**Mitigation:** Update both scripts to copy from `sdk/lib/src/` instead of
`probes/bridge/`. This is a two-line change per script. Alternatively, have
the scripts copy the entire `sdk/` directory as a path dependency.

### Risk 2: Flutter app's renamed imports

The Flutter copies use `blood_wire.dart`, `blood_client.dart`, etc. with
rewritten internal imports. Switching to `package:` imports means updating
every `import 'blood/blood_*.dart'` in the Flutter app to
`import 'package:vehicoule_blood_sdk/...'`. The Flutter app has ~13 files
in `lib/blood/`; at least `blood_host.dart` imports four of the copied
files directly.

**Mitigation:** This is a one-time mechanical change in the Flutter app.
The Dart analyzer catches any missed import. The Flutter app's own tests
(`flutter test --no-pub`) verify behavior is unchanged.

### Risk 3: `check_provider_sync.sh` becomes obsolete

The sync script exists because `provider_client.dart` is copied to Flutter.
After migration, there are no copies, so the script has nothing to check.

**Mitigation:** Remove `sdk/check_provider_sync.sh` and its invocation in
`sdk/acceptance.sh` (line 38) after the Flutter app switches to the package
dependency. Keep it until the Flutter migration is confirmed complete.

### Risk 4: `sdk/build.sh` references `sdk/provider_client.dart`

`sdk/build.sh` line 93 runs `dart "$sdk_dir/provider_client_test.dart"`.
The test file imports `provider_client.dart` by relative path. After
migration, `sdk/provider_client.dart` is a shim — the test still works
(verified by the prototype), but the test file itself should eventually
move into the package's `test/` directory.

**Mitigation:** No immediate action needed; shims keep the test working.
Move test files into `sdk/test/` as a follow-up cleanup.

### Risk 5: Path dependency requires the sibling checkout

A `path:` dependency means the Flutter app's build depends on the relative
location of the `vehicoule-blood` checkout. CI or other developers must
have both checkouts at the expected relative paths.

**Mitigation:** Document the expected sibling layout in both repos'
READMEs. Consider publishing the package to an internal pub server or as a
git dependency once the API stabilizes. The `publish_to: 'none'` setting
prevents accidental publication.

### Risk 6: Concurrent checkouts and branch mismatch

The Flutter app may be on a different branch than `vehicoule-blood`. A
`path:` dependency always uses whatever code is in the sibling checkout,
which may not match the Flutter app's expectations.

**Mitigation:** Pin both checkouts to compatible commits in CI. Consider a
`SDK_REVISION` file or git submodule for the SDK dependency. This risk
exists today with manual copies (worse — copies can be stale without any
indication); the path dependency at least makes the coupling visible.

### Risk 7: `dart:io` in `shell_path.dart` prevents web compilation

`shell_path.dart` imports `dart:io`, which is unavailable on the web.
If the Flutter app ever targets web, the package cannot be imported
wholesale.

**Mitigation:** The facade exports `shell_path.dart` unconditionally. If
web support is ever needed, split the facade into IO and non-IO entry
points (`vehicoule_blood_sdk.dart` and `vehicoule_blood_sdk_io.dart`).
This is not a current requirement — the Flutter app targets macOS and
Android only.

## Migration plan

### Phase 1: Create the package (this repo, no Flutter changes)

1. Create `sdk/pubspec.yaml` (name `vehicoule_blood_sdk`, `publish_to:
   'none'`, `environment: sdk: ^3.14.0`).
2. Create `sdk/lib/src/` and move the six source files into it:
   - `probes/bridge/wire.dart` → `sdk/lib/src/wire.dart`
   - `probes/bridge/client.dart` → `sdk/lib/src/client.dart`
   - `probes/bridge/owner.dart` → `sdk/lib/src/owner.dart`
   - `probes/bridge/lifecycle.dart` → `sdk/lib/src/lifecycle.dart`
   - `probes/bridge/shell_path.dart` → `sdk/lib/src/shell_path.dart`
   - `sdk/provider_client.dart` → `sdk/lib/src/provider_client.dart`
3. Create `sdk/lib/vehicoule_blood_sdk.dart` (facade with `src/` imports).
4. Replace the original files with one-line re-export shims.
5. Run `sh tools/bench/sdk_package/validate.sh` to confirm.
6. Run the full repo test suite: `./dev test`, `sh probes/bridge/replay.sh`,
   `sh probes/bridge/async.sh`, `dart sdk/provider_client_test.dart`.

At the end of Phase 1, nothing changes for any consumer. All existing
tests and scripts work identically through the shims.

### Phase 2: Update copy scripts (this repo)

7. Update `probes/bridge/flutter.sh` line 11: copy from `sdk/lib/src/`
   instead of `probes/bridge/`.
8. Update `probes/bridge/shell.sh` line 16: same change.
9. Re-run `sh probes/bridge/flutter.sh` and `sh probes/bridge/shell.sh
   macos` to confirm.

### Phase 3: Switch Flutter to package dependency (sibling repo)

10. Add `vehicoule_blood_sdk: path: ../../vehicoule-blood/sdk` to the
    Flutter app's `pubspec.yaml`.
11. Run `flutter pub get` in the Flutter app.
12. Replace all `import 'blood/blood_client.dart'` (and similar) with
    `import 'package:vehicoule_blood_sdk/vehicoule_blood_sdk.dart'` in
    Flutter's `lib/blood/` files.
13. Delete the five copied files from `lib/blood/`.
14. Run `flutter test --no-pub` and `sh sdk/acceptance.sh` to confirm.

### Phase 4: Cleanup (this repo)

15. Remove `sdk/check_provider_sync.sh` and its call in
    `sdk/acceptance.sh`.
16. Move `sdk/provider_client_test.dart`,
    `sdk/provider_shapes_test.dart`, and
    `sdk/vehicoule_blood_sdk_validation_test.dart` into `sdk/test/`.
17. Move `probes/bridge/*_test.dart` that only test SDK code into
    `sdk/test/` (keep probe-specific tests in place).
18. Remove the shims at `probes/bridge/*.dart` and `sdk/*.dart` once
    nothing imports them.
19. Update `docs/STATUS.md` and this document.

### Rollback

Each phase is independently reversible. Phase 1 is reversible by deleting
`sdk/pubspec.yaml`, `sdk/lib/`, and restoring the original files from git.
Phases 2-4 are ordinary file edits.

## Alternatives considered

### Alternative A: Update all import sites, no shims

Move files to `sdk/lib/src/` and rewrite every import across ~15 test
files and 5 shell scripts. Rejected: larger blast radius, more review
burden, no benefit over shims. Shims are zero-logic and cannot drift.

### Alternative B: Make the repo root the package

Add `pubspec.yaml` at the repo root, making `probes/bridge/` and `sdk/`
package-internal directories. Flutter would import
`package:vehicoule_blood/probes/bridge/client.dart`. Rejected: exposes
internal repository structure as public API, conflicts with the Blood
workspace layout, and puts a Dart pubspec at the root of a polyglot repo.

### Alternative C: Symlinks instead of shims

Symlink `probes/bridge/client.dart` → `../../sdk/lib/src/client.dart`.
Rejected: symlinks are fragile on Windows, confusing in git, and break when
files are copied without `-L` or `-r` flags (as the shell scripts do).

### Alternative D: Git submodule for the SDK

Extract the SDK into its own repository, consumed as a git submodule by
both checkouts. Rejected: adds repository management overhead for a package
that is tightly coupled to the Blood engine's release cycle. Revisit if
the SDK is ever consumed by a third repository.

## Prototype artifacts

| Path | Description |
| --- | --- |
| `tools/bench/sdk_package/validate.sh` | Self-contained validation script |
| `tools/bench/sdk_package/README.md` | Prototype layout documentation |
| `tools/bench/sdk_package/prototype/pubspec.yaml` | Target package manifest |
