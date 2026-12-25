# Audit: application change notifications, errors, reattachment, concurrency, backpressure

Scope: application-layer event and error semantics across clients. Sources: this checkout (`app/`, `core/`), the Rust/Dart reference at `../vehicoule` (baseline `fdbb0820`), the plugin contract at `../vehicoule-plugins` (baseline `5e7bdd4`). Paths below are repo-relative; `../` prefixes name the sibling checkout. Inspection only; nothing was executed.

## Observed behavior matrix

| Concern | Blood (`vehicoule-blood`) | Rust core (`../vehicoule`) | Dart/Kotlin host (`../vehicoule`) | Wasm guest (`../vehicoule-plugins`) |
| --- | --- | --- | --- | --- |
| Change notice | Synchronous `Change` enum per action; `.None` for no-op and stale (`app/application.blood:18`) | `SnapshotHub` watch channels per domain (`crates/vehicoule-core/src/snapshots.rs:172`); `BackendEvent` broadcast (`crates/vehicoule-core/src/playback/mod.rs:94`) | Pigeon `PlaybackEvent` over EventChannel (`apps/flutter/pigeons/playback.dart:27,448`); `MusicLibrary` ValueNotifier with revision + epoch (`apps/flutter/lib/music_library.dart:15,34`) | None: request/response only via `vehicoule_invoke` (`contract/CONTRACT.md:17`) |
| Errors | `Option`/`bool` returns; `fails{}` only on decode/link (`core/sessions.blood:335`, `core/catalog.blood:28`); no error variant in `Change` | `CoreError` (`crates/vehicoule-core/src/error.rs:8`); `PlayerSnapshot.last_error` (`snapshots.rs:95`); `BackendEvent::Error`/`SeekRejected` (`playback/mod.rs:94`) | `PlaybackProblem` (`pigeons/playback.dart:12`); `PlatformException` code `channel-error` maps to `.disconnected` (`music_library.dart:46`); `FfiError` (`crates/vehicoule-ffi/src/types.rs:20`) | JSON envelope `ok:false` + typed `error.code`; host-owned outcomes (`CONTRACT.md` §2, §4) |
| Reattachment | Host keeps `Application` across view replacement (`app/application.blood:3`); fresh session ID on restore (`core/sessions.blood:57,335`) | `FfiPlaybackBackend.attach_bridge`/`detach_bridge` (`crates/vehicoule-ffi/src/bridge.rs:449,464`); restore starts paused (`coordinator.rs`, `restore_session`) | `MusicLibrary.attach(revision)` + epoch fencing (`music_library.dart:34`); `_Link`/`_setLink` (`apps/flutter/lib/main.dart:271,534`); `ControllerLease` (`apps/flutter/android/app/src/main/kotlin/org/vehicoule/flutter/PlaybackSession.kt:307`) | Instance may be recreated; state must not be assumed to survive (`CONTRACT.md:33`) |
| Concurrency | `Load{session,serial}` fencing on `pause`/`position`/`ended` (`app/transport.blood:46-58`); `Seek.serial` + single `pending` slot (`app/transport.blood:62-88`) | Load-generation fencing; `handle_backend_event` drops non-active-load events (`coordinator.rs:1391,1400`); `SeekRejected` undoes only the matching `seek_id` (`coordinator.rs:1430`) | `PlaybackSeek.admit`/`reject` (`apps/flutter/lib/playback_clock.dart:18-38`); `_inputEpoch`/`_seekEpoch` (`main.dart:281`); epoch checks in every `MusicLibrary` reader | One call at a time per instance (`CONTRACT.md:33`) |
| Backpressure | Unpaged `items()`/`tracks()` return full arrays (`app/application.blood:31,45`) | broadcast capacity 64 (`bridge.rs:437`); `RecvError::Lagged` silently skipped (`coordinator.rs:651`); watch channels keep latest only | Paged `MusicReader` offset/limit (`music_library.dart:8`); `PlaybackClock` coarse 50 ms cadence vs VSYNC (`playback_clock.dart:56,142`); `collectLatest` cancels stale sampling (`PlaybackSession.kt:230`) | Host caps request/response sizes and requests per call (`CONTRACT.md:34`) |

## Verified gaps (code evidence, not executed)

1. **No error channel at the Blood app boundary.** `Change` (`app/application.blood:18`) has no error variant; `Application.position` returns `.None` for a stale load, a duplicate sample, and a pending seek alike (`app/application.blood:51-54`, `core/sessions.blood:130-143`). This is a documented choice (`docs/ARCHITECTURE.md`, "Application boundary"), but M2 requires testing "revoked access, retries" (`docs/ROADMAP.md`) and no typed error can originate from `app/` today. The Dart reference distinguishes these via `PlaybackProblem` (`pigeons/playback.dart:12`).
2. **No async event intake or reconnect semantics in Blood.** Every `app/` function is synchronous pull; there is no equivalent of `Connection`/`QueueChanged`/`HomeChanged` (`pigeons/playback.dart:29-44`). M4 (reconnect, restart) has no Blood-side design yet.
3. **No read-fencing revision in Blood.** The Dart reference fences async reads with `revision` + `epoch` (`music_library.dart:20,34`); `docs/MIGRATION.md` already notes "Add request generations when remote reads land". Blood `Library.serial` (`core/library.blood:17`) is an entry-ID allocator, not a mutation revision.
4. **Silent broadcast lag in the Rust coordinator.** `RecvError::Lagged(_) => {}` (`coordinator.rs:651`) discards missed `BackendEvent`s with no counter or log; no test in `crates/vehicoule-core/src/playback/tests.rs` covers lag. Watch channels reconverge state, but a lost `Ended` can strand the queue until the next event.
5. **Inconsistent error surface in `MusicLibrary.favoriteDestination`.** It collapses every failure to `false` (`music_library.dart:137-148`), while every page read in the same class maps `channel-error` to `.disconnected` vs `.failed` (`music_library.dart:46`). Callers cannot distinguish rejection from disconnection.
6. **Unpaged Blood reads vs M3.** `Application.items`/`tracks` materialize full arrays (`app/application.blood:31,45`); M3 requires bounded operations on 10,000 mixed items (`docs/ROADMAP.md`). `bench_favorites_10k` (`app/application_tests.blood`) measures 10k rows but the API itself has no paging.

## Suspected risks (inspection only, unverified by execution)

- **Seek confirmation is host-driven only.** While `pending` is set, `Application.position` drops all samples (`app/application.blood:52`); only `finish_seek` commits (`app/transport.blood:84`). Unlike `PlaybackClock._onSample`, which can confirm from a normal sample (`playback_clock.dart:366-385`), nothing in Blood enforces the documented host duty to resolve every request "including timeouts" (`docs/ARCHITECTURE.md`). A host that never calls `finish_seek` silently freezes position intake.
- **Kotlin sampling loop is unbounded.** `observeSnapshots` runs `while (true) { readPosition; tick() }` while playing (`PlaybackSession.kt:230-251`); `collectLatest` cancels on new snapshots, but a slow `readPosition` has no explicit bound.

## Desired corrections

| # | Correction | Owning layer | Deterministic acceptance scenario (including errors) |
| --- | --- | --- | --- |
| 1 | Define a typed error outcome at the app boundary (distinct from `.None` no-op/stale) before any adapter feeds events back | `app/` (Blood) | Active load; deliver `position` with a mismatched `Load` → stale marker; deliver a backend error for the active load → typed error; repeat value → `.None`. All three distinguishable |
| 2 | Specify reconnect/reattach semantics (connection-lost event, fresh session ID, paused restart) | `app/` + future host bridge | Kill the bridge mid-load; reattach with a fresh session ID; assert old-load callbacks are stale and the new session starts paused (extends `core/session_invalid_tests.blood:74`) |
| 3 | Add a mutation revision for read fencing when async reads land | `core/` + `app/` (Blood) | Start read at revision R; mutate; deliver R's reply → discarded; deliver R+1's reply → applied |
| 4 | Count and surface broadcast lag instead of silently skipping | `crates/vehicoule-core` (Rust) | Block the coordinator, overflow the capacity-64 channel (`bridge.rs:437`); assert a lag counter increments and state reconverges via watch channels |
| 5 | Map `favoriteDestination` failures to `.disconnected`/`.failed` like page reads | `apps/flutter` (Dart, reference only — do not copy into Blood) | Disconnect the channel mid-call; assert the caller receives `.disconnected`, not `false` |
| 6 | Add paged reads to the Blood app API before M3 | `app/` (Blood) | Read a 10,000-item library in pages of 500; assert stable ordering across pages |

Constraints: the Wasm guest format (`InvokeRequest`/`InvokeResponse` over `vehicoule_invoke`, `CONTRACT.md:17`) is retained unchanged; guests originate no events, so all notification design lives in the host and app layers. Corrections 1-3 and 6 must not replicate legacy defects (e.g. correction 5's conflation) into the Blood API.

## Test coverage inventory (existing, for acceptance-scenario placement)

- Blood stale-event fencing: `app/backend_tests.blood` (8 tests: removal, replay, delayed failure, end-after-pause, seek reply order, rejected seek, retired callbacks, resume selection), `app/transport_tests.blood:3`, `app/application_tests.blood:87`.
- Blood restore validation: `core/session_invalid_tests.blood` (duplicate serials, absent originals, duplicate cuts/progress, expired identities).
- Rust coordinator: `crates/vehicoule-core/src/playback/tests.rs`; no lag, no reconnect test found.
- Dart clock/seek: `apps/flutter/test/clock_test.dart`, `seek_cadence_test.dart`, `continuity_test.dart` exercise `PlaybackClock`/`PlaybackSeek`; Kotlin session leasing: `apps/flutter/android/app/src/test/kotlin/org/vehicoule/flutter/PlaybackSessionTest.kt`.
- Not inspected: `crates/vehicoule-desktop`, `probes/`, `apps/flutter/test/` bodies, conformance runner internals (`../vehicoule-plugins/conformance/`).
