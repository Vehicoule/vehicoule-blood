# Flutter shell attachment and favorite path (M4)

The proposed full M4 path covers one attached client and one favorite toggle driven through the
existing Flutter shell channels, against the Blood `Application` with controlled providers
only. Shell files below are a read-only inventory of the pinned sibling checkout
(`../../../vehicoule` from this file, `apps/flutter` under it); this document changes nothing
there. Blood-side paths are relative to this repository. Acceptance context:
[API v1 fixture limits](../core/api-v1.md#fixture-limits), [bridge feasibility](flutter-bridge.md),
[roadmap M4](../ROADMAP.md#milestones).

## Verified debug applications

Run `sh probes/bridge/shell.sh android` or `sh probes/bridge/shell.sh macos` with Flutter on PATH and locked packages cached. The script creates temporary platform runners, copies the sibling Flutter library and fonts, and builds [a debug entry point](../../probes/bridge/flutter/shell.dart.in) with VehicouleApp and PlaybackShell. Outputs live in `probes/bridge/.blood/shell`. The Android application ID is org.vehicoule.bloodprobe. The macOS application is ad-hoc signed. Both use Dart FFI with the pthread owner and API v1. Neither needs the sibling Rust host.

The native debug session seeds a three-entry duplicate-occurrence fixture queue (`[42, 43, 42]`, starting on recording 42). The controlled host maps recording 42 to `Sillage` (`vehicoule-sillage`) and recording 43 to `Lisière` (`vehicoule-lisiere`), publishing a seekable Player (`loadId` from Blood's active load) alongside a matching `Position` event (`durationMs: 180000`). Implemented actions are `start`, `toggle`, `favorite`, `seek`, `save.set` and OS-confirmed `playback.next`/`playback.previous`. Both platforms wire real OS audio over `bloodprobe/audio` and `bloodprobe/audio_events`: on Android, [BloodAudioService.kt.in](../../probes/bridge/flutter/BloodAudioService.kt.in) (`foregroundServiceType="mediaPlayback"`, `MediaStyle` notification) + [MainActivity.kt.in](../../probes/bridge/flutter/MainActivity.kt.in) drive `AudioTrack` (44.1 kHz stereo PCM), `AudioManager` focus requests and `MediaSession` (`seekTo`, `pause`, `skipToNext`, `skipToPrevious` → `EventChannel` → Dart → Blood, updating `MediaMetadata` and notification title on every skip); on macOS, [MainFlutterWindow.swift.in](../../probes/bridge/flutter/MainFlutterWindow.swift.in) drives real `AVAudioEngine` (`AVAudioSourceNode`), `MPNowPlayingInfoCenter` and `MPRemoteCommandCenter` (`nextTrackCommand`/`previousTrackCommand` updating `MPMediaItemPropertyTitle`). Reattachment reads the selected recording, active load, `position_ms` and current favorite from Blood.

## Packaged acceptance

Build with `sh probes/bridge/shell.sh android --acceptance` or `sh probes/bridge/shell.sh macos --acceptance`. Launch the separate bloodcheck debug app. It logs and renders `PASS · audio, mediasession, queue skips, queue edit, queue mode, playlists, bookmarks, saved_page, save.set, settings, seek, load change, unsave, resume, disposal, restart, rollback, corruption` only after the [scenario](../../probes/bridge/flutter/acceptance.dart.in) completes with zero `FlutterError`s. The app creates an isolated temporary database and removes it after the run.

The scenario mounts `BloodShell` inside a `ValueNotifier<Widget>` slot under `VehicouleApp`, verifies initial state (`liked == false`, `positionMs == 0`), sends a `PlaybackAction.seek` to `90000` ms through API v1 and verifies host confirmation. It then toggles playback (`PlaybackAction.toggle`): on Android 14 it verifies `foregroundActive == true` (`BloodAudioService`), real `AudioTrack` `PLAYSTATE_PLAYING` continuing to stream frames across background lifecycle (`AppLifecycleState.paused`, `159,949` / `205,931` stereo PCM frames), `AudioFocusRequest` granted, `MediaSession` active (`STATE_PLAYING`), four real OS queue skips walking the duplicate-occurrence queue `42 -> 43 -> 42 -> 43 -> 42` (`load 1 -> 2 -> 3 -> 4 -> 5`, titles `Lisière`/`Sillage`), OS `seekTo(95000)` + `pause()` round-trips confirmed through Blood API v1 (`STATE_PAUSED`) and focus ducking (`0.2` → `1.0`); on macOS it verifies real `AVAudioEngine` streaming (`47,040` frames), `MPNowPlayingInfoCenter`, OS seek/pause/duck and the same four-step `42 -> 43 -> 42 -> 43 -> 42` skip chain. It then exercises API v1 `queue.list`, `queue.enqueue`, `queue.remove`, paginated `library.saved_page` (including `stale_revision` refusal after `save.set`), `save.set(false)` / `save.set(true)`, durable `DeviceSettings` (`region: FR`, provider 2 opt-out), plus Wave 6 `queue.move`, `queue.mode` (`repeat: all`), revision-guarded playlists (`create`/`rename`/`add`/`move`/`page`/`remove`), bookmarks (`add`/`list`/`remove`) and `settings.get`/`settings.set` (`language: fr`, `theme: graphite`). It triggers a live backend load replacement (`vc_wire_replace_load`, load 5 → load 6) confirming automatic `stale_load` reattachment while preserving `90000` ms, exercises background/resume reattachment, blocks the native queue for a queued favorite during widget disposal, recovers favorite + saved state + `DeviceSettings` + Wave 6 queue mode/playlists/bookmarks/API v1 settings + `90000` ms on cold restart, exercises D30 unsave-while-playing and cold restart, then damages the temporary database to verify rollback on failed favorite, `120000` ms seek and save writes plus byte-preserving corruption refusal. This passed on Blood 0.0.21 on Apple Silicon macOS and across two fresh PIDs on the Android 14 arm64 emulator (`PIDs 471, 842`). Note for upstream shell integration: `PlaybackShell` in `vehicoule` keys its 300 ms `AnimatedSwitcher` on `mediaId`, so rapid skips across duplicate occurrences (`42 -> 43 -> 42` in under 300 ms) collide on duplicate keys in `AnimatedSwitcher`'s `Stack` unless keyed by `(mediaId, loadId)` or queue entry ID; the acceptance harness currently lets the 300 ms transition settle between skips.

## Debug checkpoint

The [path selector](../../probes/bridge/shell_path.dart) uses a dedicated org.vehicoule.bloodprobe directory under Android noBackupFilesDir or the sandboxed macOS Application Support directory. Each launch supplies a fresh session. The [adapter](../../probes/bridge/durable.blood) initializes a missing checkpoint with the three-entry duplicate-occurrence fixture queue (`[42, 43, 42]`) and accepts any non-empty persisted queue with valid track bindings across cold restarts, rejecting empty or unreadable state. The native owner (with a 65,536-byte reply buffer cap in `payload.blood`/`async.c`/`owner.dart`) persists every mutating API v1 domain (favorites, `save.set`, `playback.next`/`playback.previous`, `queue.enqueue`/`remove`/`move`/`mode`, playlists, bookmarks, `settings.set`, `DeviceSettings` and confirmed position changes) to SQLite v5 before delivering a positive response, using universal `WireSession` snapshot rollback on failed saves so in-memory state stays authoritative when reattached. The [native restart tests](../../probes/bridge/durable_test.dart) and [settings tests](../../probes/bridge/settings_test.dart) exercise all 28 API v1 operations, D30 unsave-while-playing and device settings persistence across restarts, rollback for failed mutations and corruption refusal without overwriting the damaged file. Startup still waits on the native open handshake.

## Verified widget path

Run `sh probes/bridge/flutter.sh` with Flutter on PATH and its locked packages cached. Set VEHICOULE_FLUTTER to an absolute shell directory to override the sibling location. The [suite](../../probes/bridge/flutter/favorite_test.dart.in) copies the reference sources and fonts to a temporary package and passes four `flutter_test` tests: (1) a single-view `FavoriteButton` test mapping `vehicoule-sillage` to recording 42 through `MusicLibrary`, verifying tooltip transitions, reconnect idempotency and retired-reader/unknown-identity rejection; (2) a two-view shared-owner test mounting two live Flutter `FavoriteButton` views against one shared native `WireOwner`, proving generation transitions (`1 -> 2 -> 3`), `stale_client` refusal for the retired view, reattachment convergence and persistence into a fresh SQLite v5 owner; (3) a live `WireOwner` test verifying `queue.list`, `queue.enqueue`, `queue.remove`, `library.saved_page` (`stale_revision`) and `enqueued`/`removed` push events; and (4) a live `WireOwner` cold-restart test verifying Wave 6 `queue.move`/`mode`, revision-guarded playlists, bookmarks, `settings.get`/`set` and all corresponding push events.

This exercise bypasses Pigeon platform registration. It does not launch a Runner or Android Activity. The original Pigeon alternative below remains a proposal.

## Scope

The sections below describe the original Pigeon proposal. M4 passed through the
[debug runners](#verified-debug-applications) using Dart FFI. The proposed channel
registration and platform-specific wiring remain alternatives. The tested shell
supports a controlled favorite and reattachment. Paged library reads and playback
commands still need integration. The probe exports remain private.

## Shell inventory (sibling, read-only)

| File | Seam |
| --- | --- |
| `apps/flutter/pigeons/playback.dart:100` | `Player` event carries `libraryRevision`, `track` (`Track.liked`), `selected`. |
| `apps/flutter/pigeons/playback.dart:361` | `PlaybackApi` HostApi; `favoriteDestination(revision, id, liked)` at :402 returns `PlaybackProblem?`. |
| `apps/flutter/pigeons/playback.dart:447` | `PlaybackEvents` EventChannel; the only host-to-shell event stream. |
| `apps/flutter/lib/main.dart:38` | `main()` constructs `PlaybackApi()`; every host API is gated on `android` (:38-66), so macOS currently renders a placeholder `Scaffold`. |
| `apps/flutter/lib/main.dart:600` | `_receive` `case Player()` → `_library.attach(revision)` at :604; `Connection` toggles `_Link`. |
| `apps/flutter/lib/music_library.dart:34` | `MusicLibrary.attach(revision)` mints the epoch/revision-guarded `MusicReader`. |
| `apps/flutter/lib/music_library.dart:137` | `favoriteDestination(reader, id, liked)`; maps `channel-error` to `.disconnected`, any failure to `false`. |
| `apps/flutter/lib/music/library_flow.dart:1128` | UI favorite toggle call site (destination/album/artist flows). |
| `apps/flutter/android/.../MainActivity.kt:55` | `PlaybackBridge` implements `PlaybackApi`; `attach()` (:67) registers channels, `onListen` (:75) creates one `PlaybackSession` per listen; `favoriteDestination` override at :154. |
| `apps/flutter/android/.../MainActivity.kt:415` | `configureFlutterEngine` wires `PlaybackBridge(runtime, …)`; `cleanUpFlutterEngine` (:452) detaches. |
| `apps/flutter/android/.../PlaybackSession.kt:358` | `observe()` emits `Connection`, `QueueChanged`, `HomeChanged`, then `Player(libraryRevision: …)` snapshots (:407). |
| `apps/flutter/android/.../PlaybackSession.kt:658` | `favoriteDestination`: revision mismatch → `PlaybackProblem.UNAVAILABLE`; applies via `runtime.host.setLiked` (:677) — the Rust FFI call Blood replaces. Second entry point: `send(PlaybackCommand action: .favorite)` at :1264. |
| `apps/flutter/android/.../PlaybackSession.kt:270` | `PlaybackRuntime.host: VehicouleHostInterface` — the Rust core boundary. Reimplementing it is not the smallest path. |
| `apps/flutter/macos/Runner/AppDelegate.swift` | Stock 13-line delegate; no bridge registered on macOS yet. |
| `apps/flutter/test/music_library_bridge_test.dart` | Mock-channel bridge tests, including the `…PlaybackApi.favoriteDestination` channel. |
| `apps/flutter/test/android_session.py:16` | adb/uiautomator driver with `ADD`/`REMOVE` favorites labels; `android_session_test.py` runs it against the debug APK. |
| `apps/flutter/android/app/src/debug/kotlin/org/vehicoule/flutter/Sample.kt` | Debug fixture catalog (10 tracks, one pre-liked) + `src/debug/assets/*.mp3`; release APKs exclude them (CI-enforced). |

## Blood inventory (this repository)

| File | Seam |
| --- | --- |
| `app/wire_session.blood:36` | `WireSession.dispatch(data) -> Vec<str>`: strict decode, `hello`, `attach`, `favorite.set` (:66-70, result then `favorite` event with increasing `seq`), `seek`, `position`. |
| `app/client.blood:50` | `Application.attach` mints `Client { session, generation }` (never recycled) plus `Snapshot { active, playing, favorite }`; `attached` checks the token. |
| `app/application.blood:66` | `Application.set_favorite(item, value) -> Change`; `.None` is a no-op and emits nothing. |
| `app/wire_command.blood` / `app/wire_reply.blood` | Strict API v1 decoder/encoder; all u64 are canonical decimal strings; command limit 4096 bytes. |
| `probes/compat/main.blood` | Replay runner: one process, commands as argv, replies/events on stderr; `prepare-playback` injects load 12. Transport is a harness, not a shell transport. |
| `probes/bridge/lib.blood` | cdylib exports `vc_open`/`vc_favorite`/`vc_close`/`vc_snapshot`; :33-44 is the caller-owned-buffer pattern (short buffer returns required length) to extend for variable-size wire payloads. |
| `probes/bridge/payload.blood` | Variable-size wire bridge over one `WireSession` per handle: `vc_wire_open`/`vc_wire_send`/`vc_wire_read`/`vc_wire_close`; one outstanding response, undersized caller buffer returns the required size and stays pending. |
| `probes/bridge/wire.dart` | `decodeReply` — the strict Dart reply/event decoder, reusable inside the shell. |
| `probes/bridge/fixtures/v1.json` | 17 controlled exchanges: `attach`, `favorite-set-changed/-noop/-stale-client`, `duplicate-request`, `reattach`, `retired-client`, etc. |
| `probes/bridge/check.sh`, `async.sh` | macOS cdylib probes: 100 synchronous sessions; owner-thread async delivery, 39 commands, cancellation and restart. |
| `probes/bridge/android.sh` | Cross-builds the cdylib for `aarch64-linux-android` (API 28, NDK r28+) and ABI-checks the exported symbols. Static verification only. |

## Alternative Pigeon integration

1. **Do not reimplement `VehicouleHostInterface`.** Add a debug-only parallel host behind the
   existing pigeon channels, selected by a debug flag: a new bridge class next to
   `PlaybackBridge` in `MainActivity.configureFlutterEngine` (Android), and the first bridge
   registration in `macos/Runner/AppDelegate.swift` plus ungating `lib/main.dart:38-66`
   (macOS). Dart widgets, `MusicLibrary` and `_receive` stay unchanged.
2. **Transport: in-process Blood cdylib.** macOS loads it via Dart FFI exactly as
   `probes/bridge/check.sh`/`async.sh` already do from the Dart VM. Android loads the
   `probes/bridge/android.sh` artifact via JNI in the debug target. A sidecar process speaking
   API v1 over stdio lines is the fallback if in-process loading blocks packaging.
3. **Speak API v1, not the probe scalars.** Route shell commands through
   `WireSession.dispatch` (string in, replies + events out) so the shell exercises the real
   decoder, client-generation checks and event sequencing. `probes/bridge/payload.blood`
   already exposes this as `vc_wire_send`/`vc_wire_read` with the caller-owned-buffer
   ownership model (an undersized buffer returns the required size and the response stays
   pending); the shell host loads those exports. Keep queue gates, failure injection and debug
   handles private to probes; do not freeze these exports as the public ABI.
4. **Identity mapping is the one new contract.** Shell ids are strings (`Track.id`,
   `MusicDestination.id`, e.g. debug fixture `vehicoule-sillage`); wire items are
   `{kind: track|album|video|book, id: <canonical u64 decimal>}`. The smallest path defines one
   explicit, controlled mapping at the host seam (fixture id ↔ u64) and tests it in both
   directions.
5. **Cover `favoriteDestination` first.** It is revision-guarded and its `UNAVAILABLE` on
   revision mismatch mirrors the wire's `stale_client` refusal. The player-sheet
   `send(PlaybackCommand action: .favorite)` path (`PlaybackSession.kt:1264`) follows once the
   attachment lifecycle is proven.

## Lifecycle

1. **Start.** Engine configuration registers the debug bridge; Dart `main()` builds
   `PlaybackApi()` and `PlaybackShell(events: playbackEvents(), …)` (`lib/main.dart:56`).
2. **Listen → attach.** Event-channel `onListen` opens one Blood session
   (`WireSession.new(Application.new(Library.new(), Sessions.new(id)))`), sends `hello` (id 1)
   then `attach` (id 2). The attach reply value is
   `{client: {session, generation}, active, playing, favorite}` (fixture `attach`).
3. **Snapshot → reader.** The host emits `Connection(ready: true)` then
   `Player(libraryRevision: r, track: …)`; `_receive` (`lib/main.dart:600`) calls
   `_library.attach(r)` (`lib/music_library.dart:34`), minting the epoch-guarded reader.
4. **Favorite tap.** `library_flow.dart:1128` → `MusicLibrary.favoriteDestination` (:137,
   reader/epoch check) → pigeon `favoriteDestination(revision, id, liked)` → host checks
   `revision == current` (else `PlaybackProblem.UNAVAILABLE`) → maps the id → sends
   `favorite.set` with `client: {session, generation}`.
5. **Result.** Applied with change → host bumps the library revision and emits a fresh
   `Player(libraryRevision: r')`; the shell re-attaches and stale readers return null.
   Applied with `change: null` (no-op) → no event, no bump (fixture `favorite-set-noop`).
   Refused `stale_client` → host emits `Connection(ready: false)` and re-attaches.
   Protocol `error` (`duplicate_request`, `malformed`, …) → `PlaybackProblem.FAILED`.
6. **Event ordering.** The `favorite` event carries increasing decimal `seq` within the
   session and is delivered after its result; a new attachment reconverges from a snapshot
   without replaying past events ([api-v1.md](../core/api-v1.md#results-and-events)).
7. **Reconnect.** `onCancel`/relisten or process restart → new `attach` mints
   `generation + 1` (`app/client.blood:50`); commands carrying the retired token are refused
   `stale_client` (fixture `retired-client`); request ids keep increasing within one session.
8. **Teardown.** `cleanUpFlutterEngine` → `detach` → close the Blood handle (`vc_close`
   pattern) and join the owner thread (the `async.sh` owner-thread model); in-flight shell
   calls map `channel-error` to `.disconnected`.
9. **Restart.** New process → fresh session id → `hello`/`attach`; the snapshot restores
   playing item and favorite flag (fixture `reattach`).

## Controlled providers and fixtures

- Blood side: `Application` over simulated backends (`vehicoule.Library.new()`,
  `Sessions.new(6)`); `probes/compat/main.blood` `prepare-playback` injects playback;
  `probes/bridge/fixtures/v1.json` pins every exchange, reply and event.
- Shell side: `Sample.kt` debug catalog + bundled mp3 assets; `test/android_session.py`
  drives the debug APK over adb/uiautomator and asserts the Add/Remove favorites buttons;
  `test/music_library_bridge_test.dart` fakes the pigeon channels in Dart tests.

## Test commands

Blood repository (from the root):

```sh
./dev test app                 # wire_session/wire_command/wire_reply/client/save tests
./dev check app                # type and lint gate for the app target
sh probes/bridge/replay.sh     # 17 API v1 fixtures against the Dart decoder
sh probes/bridge/check.sh      # cdylib + 100 synchronous sessions (smoke.dart)
sh probes/bridge/async.sh      # owner-thread async delivery, cancellation, restart
sh probes/bridge/android.sh    # Android arm64 cdylib cross-build + ABI check
```

Shell repository (from `apps/flutter` in the sibling checkout, per its AGENTS.md gates):

```sh
flutter test --no-pub test/music_library_bridge_test.dart   # mock-channel favorite/attach tests
flutter test --no-pub && flutter analyze --no-pub
flutter pub run pigeon --input pigeons/playback.dart        # only if the contract changes
(cd android && ./gradlew :app:testDebugUnitTest --no-daemon) # PlaybackSessionTest, PlaybackTest
python3 test/android_session_test.py                        # on-device favorites via uiautomator
flutter build apk --debug --target-platform android-arm64 --no-pub
```

## Open items

The [journey table](parity.md) tracks reconnect during live playback, production
media commands and platform permissions. Re-run the packaged acceptance scenarios
if the transport changes. The current evidence applies only to the debug FFI path.
