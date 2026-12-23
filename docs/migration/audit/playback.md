# Playback audit: transport, cancellation, stale callbacks, seeking, audio focus, background

Scope: Rust reference `vehicoule` @ fdbb082 (paths relative to it), plugin repo `vehicoule-plugins` @ 5e7bdd4, Blood `vehicoule-blood` @ 6490219 (paths relative to it). Read-only source and test inspection; nothing was executed. Wasm guest format (Contract v1.1, `vehicoule_invoke` JSON envelopes) is retained unchanged; guests never own transport (`contract/CONTRACT.md` §3, §5).

## Observed behavior matrix (code inspection unless a test is cited)

| Axis | Rust reference | Platform hosts | Blood baseline |
| --- | --- | --- | --- |
| Transport surface | `PlaybackCommand` with Play/Pause/Stop/Suspend/Next/Previous/JumpTo/Seek/Volume + guarded `*ForSelection` variants (`crates/vehicoule-core/src/playback/coordinator.rs:25`); Previous restarts when position > 3 s (coordinator.rs:903) | Android system controllers limited to play/pause/stop/seek-in-current (`apps/android/playback/src/main/java/org/vehicoule/playback/VehicoulePlaybackService.kt:128`); Flutter shell renders previous/next (`apps/flutter/lib/transport.dart`) | `app/transport.blood` (89 lines): play_music, pause(load), ended(load), seek, finish_seek only; no next/previous/stop/suspend/volume; advancement only via `Sessions.ended` (`core/sessions.blood:146`) |
| Load fencing | `load_gen` + `PendingLoad.generation`; completions and backend events dropped on mismatch (`coordinator.rs:1290`, `1391`, `1510`); test `ended_event_from_the_previous_load_cannot_advance_current_playback` (`crates/vehicoule-core/src/playback/tests.rs:995`) | Bridge matches events to `mediaId == loadId` (`apps/android/playback/src/main/java/org/vehicoule/playback/Media3PlayerBridge.kt:181`) | `Load { session, serial }`; `playing_for` rejects foreign loads (`core/sessions.blood:130`); tests `app/backend_tests.blood:3`, `core/sessions_tests.blood:125` |
| Seek fencing | `seek_gen` + `SeekCheckpoint`; `SeekRejected` clears only the matching seek_id (`coordinator.rs:1124`, `1391`); samples tagged `seek_id` (`crates/vehicoule-core/src/playback/mod.rs:67`), FFI rejects older seek_ids (`crates/vehicoule-ffi/src/bridge.rs:532`); tests `tests.rs:4882`, `5187` | Android `onSeek` rejects `seekId <= requestedSeekId` (`Media3PlayerBridge.kt:118`); Dart `PlaybackSeek.reject` rolls back only itself, 900 ms timeout (`apps/flutter/lib/playback_clock.dart:16`) | `Seek { load, target_ms, serial }`; only the newest `finish_seek` commits (`app/transport.blood:68`, `84`); both reply orders tested (`app/backend_tests.blood:74`) |
| Cancellation | `CallCancel` + `task.abort` (`coordinator.rs:1573`); `PreResolver.cancel` (`crates/vehicoule-core/src/playback/preload.rs:94`); shutdown drains progress, stops backend, fences the writer, drops the actor on a blocking thread (`coordinator.rs:680`) | Android `onDestroy`: `bridge.close()` reports final playhead, then `host.playbackSuspend()` on the single-thread executor (`VehicoulePlaybackService.kt:61`) | No async; cancellation is identity fencing only — the future host owns real cancellation |
| Retry / revocation | One automatic retry; `is_retryable_playback_error` excludes `Revoked`, `PolicyDenied`, `Cancelled` (`coordinator.rs:1725`); tests `tests.rs:617`, `2717`, `3718` | Stream errors unwrapped to FFI errors (`Media3PlayerBridge.kt:127`) | None (no backend yet) |
| Restore | `restore_session` restores queue + position, starts `Paused` (`coordinator.rs:706`) | — | `Sessions.restore` starts with `active = .None`; `decode` demands a fresh session ID and validates serials (`core/sessions.blood:64`, `335`); test `core/session_invalid_tests.blood:74` |
| Audio focus | None in core | No `AudioFocus`/`onAudioFocusChange` code anywhere (grep over kt/dart/rs/swift); Android delegates to ExoPlayer defaults: `setAudioAttributes(AudioAttributes.DEFAULT, true)`, `setHandleAudioBecomingNoisy(true)` (`VehicoulePlaybackService.kt:34`); no focus tests in `apps/android/playback/src/test` or `apps/flutter/android` tests; no macOS now-playing code | Headless; out of scope until a host adapter exists |
| Background | Desktop teardown ordered via blocking-thread drop (`coordinator.rs:680`) | Native Android: `MediaSessionService`, `foregroundServiceType="mediaPlayback"` (`apps/android/playback/src/main/AndroidManifest.xml:7`); Flutter Dart only stops an animation clock in background (`apps/flutter/lib/music/track_actions.dart:147`); Flutter Android host attaches no player bridge (no `attachPlayerBridge` under `apps/flutter/android`) | Headless; restore always paused |

## Verified gaps

1. **Blood app lacks explicit transport commands** (next/previous/jump/stop/suspend/volume/toggle) that the Rust reference (`coordinator.rs:25`), the Flutter shell (`transport.dart`) and Android system controls all expose. Only natural-end advancement exists (`core/sessions.blood:146`).
2. **Blood position samples carry no seek serial.** `Application.position` (`app/application.blood:51`) ignores samples only while a seek is pending; after `finish_seek` commits, a pre-seek sample queued in the host is accepted and rolls back the confirmed position (`core/sessions.blood:130`). Rust makes such samples detectable via `PlayheadSnapshot.seek_id` (`mod.rs:67`) plus FFI fencing (`bridge.rs:532`). `docs/ARCHITECTURE.md` assigns discarding to the host, but Blood gives the host no tag to detect them.
3. **No audio focus policy or tests in any host.** Focus behavior is whatever ExoPlayer defaults do; ducking, focus-loss during buffering, and becoming-noisy are untested.
4. **Flutter Android host has no attached player bridge**; `FfiPlaybackBackend.dispatch` silently drops transport commands when no target is attached (`crates/vehicoule-ffi/src/bridge.rs:555`) — commands report success while nothing plays.
5. **System controllers cannot skip tracks**: the session command allowlist excludes next/previous (`VehicoulePlaybackService.kt:128`).
6. **No Blood equivalent of suspend**: Android `onDestroy` depends on `host.playbackSuspend()` (`VehicoulePlaybackService.kt:75`); Blood has no stop/suspend that checkpoints position mid-load.

## Suspected risks (not executed)

- Blood core has no timeout for pending seeks; `Application.position` returns `None` while one is pending, so a host that never resolves a request freezes position updates indefinitely.
- ExoPlayer default focus handling interacts with unconfirmed/buffering loads in ways no test covers.
- Desktop mpv `seek()` returns `Ok(())` for a mismatched load_id (`crates/vehicoule-playback-desktop/src/backend.rs:519`), silently hiding dropped seeks from callers.
- Android service is `exported="true"`; external controllers rely on `isTrusted` (`VehicoulePlaybackService.kt:145`), not test-verified here.

## Desired corrections

| # | Correction | Owning layer | Acceptance scenario (deterministic, incl. errors) |
| --- | --- | --- | --- |
| 1 | Add load-fenced next/previous/jump/stop/suspend commands mirroring `coordinator.rs:25` and the >3 s Previous rule (`coordinator.rs:903`) | Blood core + app (`core/sessions.blood`, `app/transport.blood`) | Port `tests.rs:3662` (previous during in-flight load ignores stale playhead) and `tests.rs:4404`; stop on empty queue changes nothing; every command carrying a retired load returns the typed ignored result with zero state change |
| 2 | Tag position samples with the seek serial they answer so pre-seek samples are detectable | Blood app + host bridge contract | seek(800) → `finish_seek(799)` commits; a later sample tagged with the older serial leaves position at 799 (`Change.None`); untagged sample while pending stays ignored (`app/backend_tests.blood:74`) |
| 3 | Decide, document and test an audio focus policy per platform adapter (loss, transient, ducking, becoming-noisy) | Platform host adapters (Android Media3 bridge; macOS later) | Fake focus-loss during Playing → Paused with position preserved; focus gain does not auto-resume; becoming-noisy pauses; denied focus request follows the documented policy |
| 4 | Never silently drop transport commands when no player is attached | Host bridge | With no backend attached, play/seek return a typed `PlatformPlayerUnavailable`-style error, not success; attach mid-load re-checks the snapshot load_id like `Media3PlayerBridge.onLoad` (`Media3PlayerBridge.kt:58`) |
| 5 | Decide the system-controller command set (next/previous) and keep the trust check | Android host (`VehicoulePlaybackService.kt`) | Trusted controller next advances with a fresh load; untrusted controller is rejected at connect; exclusion documented in `docs/DECISIONS.md` if kept |
| 6 | When Blood gains a real backend, retain the verified fencing: single retry excluding revoked/policy errors, restore-paused with fresh session ID, suspend checkpoints position | Blood core + host adapter | Port `tests.rs:617`, `2717`, `3718`; restart restores paused at the saved position; suspend mid-load then resume starts at the last confirmed sample |

## Non-goals

- The Wasm guest format (`vehicoule-plugins/contract/CONTRACT.md`, wire `1.1`) is unchanged; guests keep search/candidates/resolve/lyrics/catalog only, and players keep receiving opaque, revocable handles (`docs/ARCHITECTURE.md` Providers).
- Do not port legacy defects already flagged in `docs/migration/audit/flutter.md`: Dart-side seek admission (`playback_clock.dart`), origin-flag command encoding, and view-layer revision fencing. Blood `Application.seek`/`finish_seek` replaces them.
- No arbitrary requirements: every correction traces to an observed gap above or a roadmap milestone (M2 cancellation and stale events, M4 Flutter integration, M5 providers and playback).
