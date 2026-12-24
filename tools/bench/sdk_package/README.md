# SDK Package Prototype

Scratch prototype for a single-source Dart SDK consumable by Flutter while
retaining standalone repository builds. See
[docs/core/sdk-package.md](../../../docs/core/sdk-package.md) for the full
design, integration risks, and migration plan.

## Contents

| Path | Purpose |
| --- | --- |
| `validate.sh` | Copies real sources into a temp directory, rearranges them into the target package layout, installs re-export shims, and runs six verification checks. No project files are modified. |
| `prototype/pubspec.yaml` | Target package manifest for `vehicoule_blood_sdk`. |

## Target package layout

```
sdk/                              # Package root (was: flat directory)
├── pubspec.yaml                  # NEW: name vehicoule_blood_sdk
├── lib/
│   ├── vehicoule_blood_sdk.dart  # Facade: exports all public API
│   └── src/
│       ├── wire.dart             # FROM probes/bridge/wire.dart
│       ├── client.dart           # FROM probes/bridge/client.dart
│       ├── owner.dart            # FROM probes/bridge/owner.dart
│       ├── lifecycle.dart        # FROM probes/bridge/lifecycle.dart
│       ├── shell_path.dart       # FROM probes/bridge/shell_path.dart
│       └── provider_client.dart  # FROM sdk/provider_client.dart
├── build.sh                      # Unchanged
├── acceptance.sh                 # Unchanged
└── check_provider_sync.sh        # Eventually removed (no more copies)

probes/bridge/
├── wire.dart                     # Shim: export '../../sdk/lib/src/wire.dart';
├── client.dart                   # Shim: export '../../sdk/lib/src/client.dart';
├── owner.dart                    # Shim: export '../../sdk/lib/src/owner.dart';
├── lifecycle.dart                # Shim: export '../../sdk/lib/src/lifecycle.dart';
├── shell_path.dart               # Shim: export '../../sdk/lib/src/shell_path.dart';
└── *_test.dart                   # Unchanged: import shims, get real code

Flutter app (../vehicoule/apps/flutter/)
├── pubspec.yaml                  # Adds: vehicoule_blood_sdk: path: ../../vehicoule-blood/sdk
└── lib/blood/
    ├── blood_wire.dart           # DELETED (was a copy)
    ├── blood_client.dart         # DELETED (was a copy)
    ├── blood_owner.dart          # DELETED (was a copy)
    ├── blood_shell_path.dart     # DELETED (was a copy)
    ├── blood_provider_client.dart # DELETED (was a copy)
    └── blood_host.dart           # Imports switch to package:vehicoule_blood_sdk/
```

## Running the validation

```sh
sh tools/bench/sdk_package/validate.sh          # clean up temp dir on exit
sh tools/bench/sdk_package/validate.sh --keep   # preserve temp dir for inspection
```

The script verifies:

1. `dart analyze` is clean on the rearranged package
2. `wire_test.dart` passes through the shim (original import path)
3. `client_test.dart` passes through the shim (original import path)
4. A simulated Flutter consumer resolves `package:vehicoule_blood_sdk`
5. Shim and real-source imports share type identity (same `runtimeType`)
6. Facade argument validation works via `package:` import

All checks run in a temporary directory. No project files are read-write
modified; the script only copies from the repo into the temp workspace.
