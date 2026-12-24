# Flutter build and SDK pipeline

The [Flutter client](../DECISIONS.md#d63) in [apps/flutter](../../apps/flutter/README.md) loads three native libraries built by this repository (D66). Run commands from the Blood repository root unless noted; Flutter package commands run from `apps/flutter`. The [wire fixtures](api-v1.md) describe compatibility checks. The binary ABI can still change.

## Pinned sources

| Component | Pin | Enforced by |
| --- | --- | --- |
| Blood toolchain | `0.0.22` ([workspace.blood](../../workspace.blood)) | `./dev` launcher selects the checkout toolchain; `./dev doctor` inspects versions |
| Rust runtime sibling (`vehicoule`) | commit `fdbb0820e47b6c6c59d0eca2e90a6a992217fe4e` | `sdk/build.sh` and `probes/providers/android.sh` via `git cat-file -e "$pin^{commit}"`; `probes/providers/host.sh` additionally requires `HEAD == $pin` |
| Plugin sibling (`vehicoule-plugins`) | commit `5e7bdd44eca1660825f5667f61e96e9dc7473852` (catalogue revision 9) | `probes/providers/pinned.sh` refuses any other `HEAD`; override path with `VEHICOULE_PLUGINS` |
| Signed catalogue expiry | 2027-01-21 23:10:46 UTC | verifier checks the trust anchor against the current clock; refresh the pin after expiry ([STATUS.md](../STATUS.md)) |
| Android NDK | `30.0.16248370` at `$HOME/Library/Android/sdk/ndk/30.0.16248370` (r28+ required; r27 rejects Blood's LLVM IR) | `probes/bridge/android.sh`, `probes/providers/android.sh`; override with `ANDROID_NDK_HOME` |
| Android target | `aarch64-linux-android`, fixed API 28, 16 KiB `max-page-size` | `probes/bridge/android.sh`, `probes/providers/android.sh` (`-Wl,-z,max-page-size=16384`) |
| Published guests | YTM `0.4.1` (search, resolve-stream), LRCLIB `0.3.0` (lyrics) | embedded in the pinned catalogue; neither declares video or books |

Pinned builds archive both siblings with `git archive` into a `mktemp` scratch dir and compile there with `CARGO_NET_OFFLINE=true`, `--locked --offline`; the archived Rust and published plugin sources exclude working tree edits. The host adapter and opt-in Blood guest binaries are local build inputs.

## SDK artifacts and build commands

Unified entry point ([sdk/build.sh](../../sdk/build.sh)):

```sh
sh sdk/build.sh [all|macos|android|providers-macos|providers-android]
```

Outputs (already present under [sdk/dist](../../sdk/dist)):

| Path | Contents |
| --- | --- |
| `sdk/dist/macos/` | `libvehicoule_blood.dylib`, `libvehicoule_owner.dylib`, `libvehicoule_providers.dylib` |
| `sdk/dist/android-arm64/` | `libvehicoule_blood.so`, `libvehicoule_owner.so`, `libvehicoule_providers.so` |

### Bridge libraries (Blood cdylib + native owner)

- macOS (`build_bridge_macos` in `sdk/build.sh`): `blood build bridgeprobe.open_session --emit cdylib --emit-header <tmp>/probe.h -o sdk/dist/macos/libvehicoule_blood.dylib` from `probes/bridge`, then `install_name_tool -id @loader_path/libvehicoule_blood.dylib`, then compiles `probes/bridge/async.c` with `cc -dynamiclib -std=c11 -Wall -Wextra -Wpedantic -Werror` into `libvehicoule_owner.dylib` (`-Wl,-rpath,@loader_path`, id `@loader_path/libvehicoule_owner.dylib`).
- Android (`probes/bridge/android.sh [new-jniLibs-directory]`): same `blood build` with `--target aarch64-linux-android`, then links `async.c` with the NDK `aarch64-linux-android28-clang` (`-shared -fPIC -Wl,-z,defs,-soname,libvehicoule_owner.so`). Static host-side checks only — no device or emulator is involved: ELF64/DYN/AArch64, `libc.so`+`libdl.so`, exact exported ABI (16 `vc_*` probe entry points — `vc_app_open vc_close vc_favorite vc_open vc_snapshot vc_persistent_open vc_shell_open vc_wire_close vc_wire_open vc_wire_read vc_wire_replace_load vc_wire_send vc_wire_set_region vc_wire_set_provider_disabled vc_wire_device_check vc_wire_set_saved` — plus 5 cdylib runtime helpers), 14 required Android owner entry points (the diagnostic build also exports `vca_pending` and `vca_set_gate`), generated-header declarations, and 16 KiB `LOAD` segment alignment on both libraries. With an output argument it stages `arm64-v8a/` for a debug `jniLibs` source set; the directory must not pre-exist.
- The bridge package ([probes/bridge/package.blood](../../probes/bridge/package.blood)) declares the 16 `vc_*` FFI symbols; `payload.blood` caps replies at 65,536 bytes with caller-owned buffers (an undersized buffer returns the required size and the response stays pending).

### Provider host library (Rust cdylib, `vcp_*` ABI)

- macOS (`build_providers_macos`): requires macOS plus `cargo rustc git tar nm install_name_tool`. Archives the pinned siblings, copies `probes/providers/host/{Cargo.toml,Cargo.lock}` and `src/{lib.rs,live.rs,sdk_ffi.rs}` into scratch, then `cargo build --manifest-path … --release --locked --offline --quiet` (adds `--features live` when `VCP_LIVE=1`), bounded by `gtimeout`/`timeout` (`REPLAY_TIMEOUT`, default 300 s, `-k 5`). Copies `libprovider_host_probe.dylib` to `sdk/dist/macos/libvehicoule_providers.dylib`, sets id `@loader_path/libvehicoule_providers.dylib`, and verifies all 20 `VCP_SYMBOLS` with `nm -gU`: `vcp_open vcp_status vcp_activate vcp_reactivate vcp_deactivate vcp_search vcp_resolve vcp_lyrics vcp_lyrics_search vcp_last_error vcp_catalog_home vcp_catalog_album vcp_catalog_artist vcp_catalog_playlist vcp_catalog_explore vcp_catalog_moods_genres vcp_catalog_category vcp_artwork vcp_resolve_playback_url vcp_close`.
- Android (`probes/providers/android.sh [output.so]`, invoked by `sdk/build.sh`): same scratch archive, cross-builds with `--target aarch64-linux-android` and the pinned NDK linker, then checks ELF64/DYN/AArch64, `libc.so`+`libdl.so`, 28 exported symbols (8 `fixture_*` probe symbols plus the 20 `vcp_*` above) and 16 KiB `LOAD` alignment. Prints `PASS … static ELF checks only` — it does not run the library.
- After a macOS providers build, `sdk/build.sh` runs the Dart end-to-end test: `VCP_LIVE=$VCP_LIVE dart sdk/provider_client_test.dart sdk/dist/macos/libvehicoule_providers.dylib` (dart is searched on `PATH`, then `~/.local/flutter/bin`). The test defaults to that same dylib path when run directly.

### Dart SDK facade

[sdk/vehicoule_blood_sdk.dart](../../sdk/vehicoule_blood_sdk.dart) re-exports the wire decoder, `BridgeClient`, `ShellLifecycle`, `WireOwner`, the checkpoint path validator and [sdk/provider_client.dart](../../sdk/provider_client.dart) (`ProviderHost`, pure `dart:ffi`, zero pub dependencies). `VehicouleBloodSdk.open({ownerLibrary, sessionId, checkpointPath, providerLibrary, providerTrustDir, providerLiveMode, …})` starts the owner, connects and attaches the client, and optionally opens the provider host; any failure closes everything before rethrowing. `ProviderHost` binds `vcp_*` with caller-owned buffer size-probing; `vcp_resolve_playback_url` is intentionally **not** bound in Dart so raw stream URLs never cross the FFI boundary. `vcp_lyrics_search`, `vcp_catalog_explore`, `vcp_catalog_moods_genres`, `vcp_catalog_category` and `vcp_last_error` are looked up optionally (missing symbol → `null`, older dylibs keep working).

## Runtime paths

Production host resolution lives in the Flutter app (`apps/flutter/lib/blood/blood_host.dart`, `BloodCoreHost.openNative`):

1. Explicit `ownerLibraryPath` / `providerLibraryPath` arguments win.
2. Android loads `libvehicoule_owner.so` / `libvehicoule_providers.so` by soname from the APK `jniLibs` (`arm64-v8a`).
3. macOS tries `Contents/Frameworks/<file>` next to the executable, then `VEHICOULE_BLOOD_SDK_DIR/[macos|linux]/<file>`, then development checkout candidates relative to cwd/executable (`<repo>/sdk/dist/macos/<file>` or `apps/flutter/../../sdk/dist/macos/<file>`).
4. A missing owner library throws `BloodHostUnavailableException`. The provider library is optional: any open failure continues with Blood Core alone, and `providerLiveMode: true` falls back to offline mode on `ProviderHostException`.

Checkpoint and trust paths: `selectShellPath(supportDirectory, checkpointNamespace)` (`blood_shell_path.dart`) yields `<supportDirectory>/<namespace>/checkpoint.db` (default namespace `blood-v1`; owner-only directory permissions, symlinks and unexpected file types refused). The default provider trust dir is `<supportDirectory>/<namespace>-providers`. `VEHICOULE_BLOOD_DATA_DIR` overrides the support directory. The owner starts via `vca_wire_start` (or `vca_shell_start` for the debug shell) in `blood_owner.dart`; enqueue failure code `-2` means the owner queue is full.

Probe outputs (not production): `sh probes/bridge/shell.sh android|macos [--acceptance]` builds debug runners into `probes/bridge/.blood/shell/` (`bloodprobe.apk`/`.app`, or `bloodcheck` with `--acceptance`); `sh probes/providers/device.sh` builds `probes/providers/.blood/device/provider.apk`. The debug APK embeds test fixtures and is unsuitable for distribution.

## Flags and environment

| Variable | Default | Effect |
| --- | --- | --- |
| `VCP_LIVE` | `0` | `1` adds `--features live` to the provider-host cargo build and passes live mode to the Dart test. The default build has no live handler; the live build refuses recorded fixture commands. |
| `VCP_BLOOD_PLUGINS` | `0` | `1` runs `probes/providers/blood-v12-patch.sh` inside the scratch dir (dev v1.2 pipeline, below). Default builds are unchanged. |
| `VEHICOULE_PLUGINS` | `../../../vehicoule-plugins` | Plugin sibling location for `pinned.sh`. |
| `BLOOD_PLUGINS_REPO` | `../../../vehicoule-plugins-blood` | Blood-built WASM source repo for `blood-v12-patch.sh` (needs `catalog/stage.mjs`, `plugins/ytm/ytm.wasm`, `plugins/lrclib/lrclib.wasm`, and `node`). |
| `VEHICOULE_FLUTTER` | `../../apps/flutter` (from `probes/bridge`) | Flutter shell source dir for `probes/bridge/flutter.sh` and `shell.sh`. |
| `REPLAY_TIMEOUT` | `300` | Positive-integer seconds bounding provider probe builds/runs. |
| `ANDROID_NDK_HOME` | pinned `30.0.16248370` | NDK override (must be r28+). |
| `VEHICOULE_BLOOD_SDK_DIR` | unset | Native library search root in the production Flutter host. |
| `VEHICOULE_BLOOD_DATA_DIR` | unset | Support-directory override in the production Flutter host. |

## Dev vs published trust separation

**Published (default, `VCP_BLOOD_PLUGINS=0`).** The provider host embeds the pinned catalogue at `5e7bdd4…` (revision 9): the production trust anchor, the two signed Wasm releases (YTM 0.4.1, LRCLIB 0.3.0) and recorded HTTP responses. Online activation verifies the catalogue against the trust anchor at the current time; with a `trustDir`, verified state persists as `*.trust.json` plus `*.installed.json` slot metadata, and later offline opens restore it via `vcp_reactivate`. The catalogue expires 2027-01-21 23:10:46 UTC — refresh the pin after expiry.

**Dev (`VCP_BLOOD_PLUGINS=1`).** `probes/providers/blood-v12-patch.sh` runs strictly inside the scratch build dir and never touches the real sibling repos. It stages Blood-built `ytm.wasm` as `org.vehicoule.ytm@0.5.0` (contract 1.2, capabilities `search,candidates,resolve-stream,lyrics-search,catalog,catalog-explore`) and `lrclib.wasm` as `org.vehicoule.lrclib@0.3.1` (contract 1.0, `lyrics`) via `stage.mjs stage`, then `stage.mjs dev-sign` with **ephemeral keys in a mktemp dir** (`--channel dev --expires-days 30 --revision 1`) and `stage.mjs verify`. It copies the dev-signed catalogue into the scratch archive and patches the scratch Rust sources, failing loudly when any target string is absent: `CONTRACT_MINOR` 1→2, `CAPABILITIES` += `catalog-explore` (the pinned `vehicoule-trust` list predates wire 1.2 and would reject it), preflight `max_http_response_bytes` 2→4 MiB, `max_http_calls` 12→24 and `default_fuel` 250 million → 1 billion, host `MAX_OUTPUT_BYTES` 1→4 MiB, embedded WASM paths 0.4.1→0.5.0 / 0.3.0→0.3.1, and `trust_dir` isolation appending `.join("blood-v12")` in `open_session_impl`.

**Separation guarantee and its limit.** The `blood-v12` trust-dir subdirectory keeps dev session state (`*.trust.json` / `*.installed.json`) away from published slots in the parent directory, so dev runs neither read nor overwrite published trust. The guarantee is path isolation only: dev keys are ephemeral and dev catalogue entries expire after 30 days; a dev-signed build is not a published artifact and says nothing about production catalogue verification.

## Offline and online tests

Offline (recorded responses, `CARGO_NET_OFFLINE=true`, no network):

```sh
sh probes/providers/replay.sh        # 32 checks across both published binaries
sh probes/providers/host.sh          # 37 Rust host tests + multi-process Blood trust lifecycle
sh probes/providers/verify.sh self-test   # catalogue verifier accepts both releases, rejects 5 tamper cases
sh probes/providers/android.sh       # Android arm64 cross-build + static ELF/ABI checks (no device)
sh probes/bridge/android.sh          # bridge cross-build + ABI check (no device)
dart sdk/provider_client_test.dart   # E2E vs sdk/dist/macos dylib: open, status, activate, search,
                                     # resolve, lyrics, deactivate, offline reactivate, tamper refusal
sh probes/bridge/replay.sh           # 78 API v1 exchanges, 29 events, Dart decoder
sh probes/bridge/check.sh            # cdylib + 100 synchronous sessions
sh probes/bridge/async.sh            # owner-thread async delivery, cancellation, restart
sh probes/bridge/flutter.sh          # 4 flutter_test widget tests (flutter pub get --offline --enforce-lockfile)
./dev test core && ./dev test app    # Blood core/application suites
```

`host.sh` also exercises the true multi-process persisted-trust lifecycle across five fresh Blood processes: install, offline restore with online `activate` refused (`-3`), and fail-closed refusal on missing (`-9`), corrupt (`-9`) and tampered (`-10`) state.

### Opt-in builds and live macOS probes

```sh
VCP_LIVE=1 sh sdk/build.sh providers-macos   # builds with --features live, then checks live session admission without a live query
sh probes/providers/host.sh live-lyrics      # fixed public track to LRCLIB; 15 s host deadline, 35 s script bound
sh probes/providers/host.sh live-ytm         # fixed public query "Queen Bohemian Rhapsody" + first-track resolve
```

The live scripts build offline first, then explicitly enable the network for the probe only; the live binary refuses recorded commands (exit 5) and the default binary has no live handler. Live probes use no credentials or library data; the adapter discards artwork and stream URLs before returning data to Blood. The Android build also accepts `VCP_LIVE=1`. Its static checks do not exercise HTTP.

Packaged Flutter acceptance (debug runners, real OS audio): `sh probes/bridge/shell.sh android --acceptance` / `sh probes/bridge/shell.sh macos --acceptance`; see [flutter-shell.md](../migration/flutter-shell.md#packaged-acceptance) for the verified scenario and its limits.

## Failure modes

Build-time: `pinned.sh` exits 1 when the plugins sibling `HEAD` differs from `5e7bdd4…`; `sdk/build.sh`/`android.sh` fail with `Expected vehicoule commit fdbb082…` when the runtime pin is missing; NDK r27 rejects Blood's LLVM IR (`@llvm.fshr.i64`) — use r28+; a missing cached Rust std for `aarch64-linux-android` fails the cross-build; any exported-symbol mismatch, missing header declaration or non-16-KiB `LOAD` segment fails the ABI check; `blood-v12-patch.sh` fails loudly on any patch no-match and refuses to run without `stage.mjs`/the built WASM files (`run plugins/ytm/build.sh first`).

Provider runtime (`ProviderHostException.code` in [provider_client.dart](../../sdk/provider_client.dart)): `-1` invalid args/handle, `-2` output exceeds ABI buffer limit, `-3` host runtime error (also online `activate` refused in an offline-restored session), `-4` native panic caught at the FFI boundary, `-5` unsupported mode/unknown plugin/missing optional symbol, `-7` plugin not installed or not active, `-8` grant revoked mid-flight, `-9` persisted trust missing/corrupt/evicted, `-10` signature or digest verification failed, `-11` host-enforced cooldown, `-12` upstream 429 (arms cooldown), `-13` transport offline, `-14` timeout, `-15` egress policy denied. `vcp_open` returns handle `0` on failure. `vcp_last_error` (when exported) preserves the vetted upstream `providerCode`, `retryAfterMs` and contract `errorCode`.

v1.2 search and catalog: `catalogExplore`, `catalogMoodsGenres` and `catalogCategory` throw `unsupported` (`-5`) when the loaded dylib predates the symbol ("not exported by this provider host library") or when the plugin negotiates wire 1.0/1.1 (the plugin answers `unsupported_format`); `catalogCategory` additionally requires a non-empty `params` token from the originating navigation button. Shelves on wire 1.0/1.1 carry empty `buttons`. In the production search backend (`blood_search_backend.dart`), an `unsupported` error on a non-track kind is treated as a capability gap, not an outage (the provider is not added to `failedProviders`); lyrics `no_match` is omitted from `failedProviders`; every other provider failure is collected into `SearchResponse.failedProviders` so the UI can show why results are missing. A monotonically increasing search epoch fences responses: `cancelSearch` or a newer query drops stale results silently. `lyricsSearch` falls back to legacy `lyrics` only on `unsupported` (missing symbol or plugin lacking the capability) or `errorCode == 'unsupported_format'`.

Wire extension ops ([app/wire_extensions.blood](../../app/wire_extensions.blood), routed from `app/wire_session.blood`): `search_history_record/remove/clear/list`, `classify_explore_shelf`, `classify_explore_button`, `search_local`. Decoding is strict (`WireDecodeError` on unknown fields, wrong types, overflow); unknown, oversized (>4096-byte command limit) or unparseable ops fall through to the core decoder untouched. `search_local` replies are bounded at 128 hits (`MAX_WIRE_SEARCH_HITS`). Recording/removing/clearing an absent history entry is a no-op (`change: null`, no event). Search history is in-memory per `WireSession` — hosts that want it durable must persist the `search_history_list` reply themselves. The Blood-side search coordinator ([search.md](search.md)) rejects duplicate providers, keeps a failed provider distinct from a successful empty response, and preserves partial results when one provider misses its deadline.

Bridge/wire: replayed or lower request IDs yield `duplicate_request`; retired client tokens yield `stale_client`; load replacement yields `stale_load`; paginated reads after mutation yield `stale_revision`; the reply buffer cap is 65,536 bytes with caller-owned size-probing.

## Product host acceptance

Run `sh sdk/acceptance.sh` on macOS with the Flutter sibling and dependencies available locally. This rebuilds the SDK with the pinned offline providers, then runs the real Flutter host against staged native libraries. It replaces local macOS SDK build outputs. Rebuild the desired provider variant afterwards. The clean-start test uses a temporary database and a silent audio adapter. Passing it verifies state restoration, not OS playback. The script rejects skips and empty test selections.

## Verification status and open items

Verified on Apple Silicon macOS and the Android 14 arm64 emulator per [STATUS.md](../STATUS.md): offline replay, the multi-process trust lifecycle, the Dart provider E2E, bridge async/durable suites, the 4 widget tests, and packaged `bloodcheck` acceptance on both platforms. Static Android cross-build checks are host-side only. Not established by anything in this document: a frozen binary ABI, live Android HTTP, cancellation during pure Wasm computation, wall-clock deadlines without HTTP, real remote downloads, cross-device sync transport (D22), and rapid duplicate skips or cold starts through the product's `BloodCoreHost` (the packaged acceptance exercises the diagnostic `BloodShell`; separate evidence is still needed, per [flutter-shell.md](../migration/flutter-shell.md#packaged-acceptance)). Performance claims for the production host follow the sibling `flutter-performance` skill (profile mode, release confirmation, emulator results labelled separately) and are not asserted here.
