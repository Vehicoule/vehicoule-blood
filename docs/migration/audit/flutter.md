# Flutter shell coupling and bridge audit

Scope: legacy checkout `vehicoule@fdbb0820` (paths relative to it), plugin repo `vehicoule-plugins@5e7bdd4`, Blood baseline `vehicoule-blood` (paths relative to it). Source and test inspection only; nothing was executed. Wasm guest format (Contract v1.1, `vehicoule_invoke` JSON envelopes, no WASI) is retained unchanged.

## Bridge chain (concrete calls)

```text
Dart widget → Pigeon HostApi (method channel) → Kotlin PlaybackSession → UniFFI VehicouleHost → vehicoule-core → plugins-host → Wasm guest
Dart widget ← Pigeon EventChannel ← Kotlin PlaybackBridge ← UniFFI SnapshotObserver ← SnapshotHub (Rust)
```

| Layer | Path | Key symbols | Notes |
| --- | --- | --- | --- |
| Pigeon contract | `apps/flutter/pigeons/playback.dart` (836 lines) | `PlaybackApi` (24 methods), `AudioImportApi`, `PluginApi`, `ArtworkApi`, `SearchApi`, `CatalogApi`, `PlaybackEvents` | One file regenerates `lib/playback.g.dart` + `Playback.g.kt`; 61 Dart files import the generated types |
| Dart shell | `apps/flutter/lib/main.dart` (1087 lines) | `PlaybackShell`, `_PlaybackShellState._send`, `_sendQueue`, `_allows`, `_receive`, `_setLink` | God-widget: transport, connection FSM (`_Link`), command admission, queue/lyrics fetch fencing, gateway wiring and build all in one State |
| Dart paging | `apps/flutter/lib/music_library.dart` | `MusicLibrary extends ValueNotifier<MusicReader?>` | Revision/epoch fencing in Dart; holds `PlaybackApi` directly |
| Dart seek | `apps/flutter/lib/playback_clock.dart` | `PlaybackClock`, `PlaybackSeek.admit/reject` | Client-side seek admission (`_seekConfirmWindowMs=500`, `_seekTimeout=900ms`) duplicates logic Blood now owns |
| Dart gateways | `apps/flutter/lib/home/pigeon_home_gateway.dart`, `explore/pigeon_explore_gateway.dart`, `search/pigeon_search_backend.dart`, `player/pigeon_player_actions_gateway.dart` | `PigeonHomeGateway`, `HomeController` (generation-fenced) | Correct seam pattern; keep and generalize |
| Kotlin host | `apps/flutter/android/.../PlaybackSession.kt` (1553), `MainActivity.kt` (479), `CatalogBridge.kt` (926), `SearchBridge.kt` (334) | `PlaybackBridge`, `PlaybackSession`, `observePlayback` | Second state machine translating Pigeon↔Ffi types; emits `Connection(ready=false)` + `Player(problem=STORAGE)` on exception |
| Rust FFI | `crates/vehicoule-ffi/src/lib.rs` (8222), `bridge.rs` (711) | `VehicouleHost` (~130 exported fns), `FfiPlaybackBackend`, `SnapshotObserverRelay` (5 kinds), `PlatformPlayerBridge`, `StreamTokenRegistry` (max 32), `EgressStreamHandle` | Opaque stream tokens keep raw URLs off FFI; revocable zero-fill streams |
| Rust core | `crates/vehicoule-core/src/playback/coordinator.rs`, `queue.rs`, `resolver.rs`, `snapshots.rs`, `db.rs` | `PlaybackCoordinator`, `SnapshotHub` | Domain state, persistence, playback decisions |

## Observation matrix

| # | Observed behavior (evidence) | Status | Desired correction | Owning layer | Acceptance scenario (deterministic) |
| --- | --- | --- | --- | --- | --- |
| 1 | `PlaybackShell` State concentrates bridge client, connection FSM, admission control, fetch fencing and rendering (`main.dart`, `_PlaybackShellState`) | Verified gap | Extract a bridge abstraction; views call application operations, not Pigeon APIs | Bridge | Widget test: recreate view mid-load; late event cannot advance replacement queue |
| 2 | Shell is Android-only: `main.dart:36` `defaultTargetPlatform == .android`; non-Android renders `Text('Vehicoule')` stub; desktop is separate Kotlin/Compose (`apps/desktop/`) | Verified gap | Wire macOS host to the same bridge; M4 requires Android + macOS | Platform host | Launch on macOS: initial state, changes, disposal, reconnect, restart all verified |
| 3 | `PlaybackCommand` carries 9 nullable origin flags (`fromLikedTracks`, `fromListening`, `parentId`, `playlistId`, `localOrigin`, `downloadId`, `fromQueue`, `fromCatalog`, `queueIds`); Dart computes them via `_hasConflictingOrigins` | Verified gap | Host resolves queue context from typed entry IDs; strip origin flags from the wire | App + bridge | Command with conflicting origins is rejected host-side with a typed error, not silently dropped in Dart |
| 4 | `PlaybackSeek.admit/reject` + `PlaybackClock` re-implement seek serialization in Dart | Verified gap | Use Blood `Application.seek`/`finish_seek` (`app/transport.blood`); delete Dart-side admission | Core/app | Two seeks on one load, reversed replies: late rejection never undoes the newer seek |
| 5 | `MusicLibrary` pager fences revisions in Dart and calls `PlaybackApi` directly | Verified gap | Move paging/cancellation into the bridge; views borrow rows by stable ID | Bridge | Page read with stale revision returns "expired", never an empty page |
| 6 | 61 Dart files import `playback.g.dart`; generated DTOs (`Track`, `Player`, `QueueSnapshot`) leak into UI layer | Verified gap | Views depend on domain models; bridge DTOs stay inside the bridge module | Bridge | Grep test: zero imports of generated bridge types outside the bridge module |
| 7 | `PlaybackApi` mixes playback, library, playlists, downloads, lyrics, settings in 24 methods | Verified gap | Split into per-concern interfaces; regenerating one must not touch others | Bridge contract | Change to lyrics API leaves playback interface untouched (CI diff check) |
| 8 | Two parallel event paths: Pigeon `PlaybackEvents` channel and UniFFI `SnapshotObserver` (`MainActivity.kt` uses both) | Suspected risk | Unify on one ordered event stream from the host | Host bridge | Event ordering test: snapshot version N+1 never arrives before N |
| 9 | Kotlin `PlaybackSession` (1553 lines) is a second state machine alongside Dart `_PlaybackShellState` and Rust `PlaybackCoordinator` | Suspected risk | Keep Kotlin as a thin translator; state machines live in exactly one layer | Host bridge | Fault injection: kill Kotlin mid-command; Dart observes `disconnected`, not a half-state |
| 10 | `HomeController` generation fencing and gateway pattern (`home_controller.dart`, `pigeon_home_gateway.dart`) | Verified good | Keep as the template for all bridge gateways | Bridge | Superseded refresh reply never overwrites newer state; spinner always releases |
| 11 | `StreamTokenRegistry` caps registered streams at 32 with LRU eviction and grant revocation (`bridge.rs`) | Verified good | Retain; port to Blood host adapter unchanged in spirit | Host adapter | 33rd stream evicts LRU non-active entry; revoked grant zero-fills reads |
| 12 | Plugin contract v1.1: single `vehicoule_invoke` export, JSON envelopes, host-enforced preflight/fuel/egress (`vehicoule-plugins/contract/CONTRACT.md`) | Verified good | Retain Wasm guest format; Blood host implements the same contract | Plugins host | Conformance runner passes against pinned catalog `5e7bdd4` |

## Minimal incremental migration path (M1 → M4)

1. **M1 (current):** Stand up one Dart→Blood call through a minimal bridge. Prove result disposal, one event round-trip and teardown, or document a verified alternative (ROADMAP M1 exit criterion). Use the `PigeonHomeGateway` pattern as the template.
2. **M2:** Route library, queue and transport reads through Blood `Application` (`app/application.blood`, `app/transport.blood`). Delete Dart-side admission (`_allows`, `_hasConflictingOrigins`, `PlaybackSeek`). Kotlin becomes a thin Pigeon↔Blood translator.
3. **M3:** Move persistence to the versioned checkpoint adapter (`storage/checkpoint.blood`). Verify restart with paused restore and source re-resolution.
4. **M4:** Drive the same Blood application from the Flutter shell on Android and macOS. Verify initial state, changes, disposal, reconnect and restart with controlled providers.

Do not copy legacy defects forward: the Dart-side seek clock, origin-flag command encoding, revision fencing in views, and the three-layer state machine duplication are defects to correct, not behaviors to preserve. Behavior worth preserving is listed in `docs/MIGRATION.md` (occurrence IDs, shuffle/restore, delayed seek rejection, stale refresh fencing).
