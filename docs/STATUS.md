# Project status

**M5 active.** M4 passed the controlled favorite journey on macOS and the Android 14 emulator. M3 passed on Apple Silicon with 472 core and application tests, 31 storage scenarios and 17 [API v1 exchanges](core/api-v1.md) replayed between Dart and Blood. M2 passed the controlled headless scenarios on Apple Silicon (411 core and application tests). The M1 inventory and macOS Dart feasibility trial are complete. M0 was verified on Apple Silicon. The previous branch is preserved at tag `archive/pre-core-first` (aa716b5). Use the [new milestones](ROADMAP.md#milestones).

## Toolchain

Blood 0.0.20 passed 521 core and application tests without the verdict cache. The project skill, Nix archive, standalone manifests and package locks follow the same release. The upgrade changes compiler caches and package pins. The application still reads and writes checkpoint v5. Earlier milestone measurements retain their original compiler version.

## Working baseline

- [Core](../core/) and [application](../app/) cover library actions, source choice, editable queues, shuffle, repeat, seek and progress with simulated backends.
- [Storage](../storage/) restores versioned library and session checkpoints on macOS. Library JSON v1 to v2 migration preserves existing items and adds named bookmarks. Database v4 restores the three catalogues, stream associations and device settings alongside history and recording details. Database v5 adds explicit plugin and media identifiers. Databases v1 through v4 upgrade on save. The [restart probe](../probes/storage/README.md) covers 36 scenarios, including damaged files, missing rows, foreign schemas and interrupted upgrades. Killing the engine during commit and power-loss recovery remain untested. The [macOS measurements](../probes/storage/MEASURE.md) cover 10,000 mixed items, restart and a favorite edit. The Android emulator also restores a debug favorite. Full migration and scale probes remain macOS-only.
- [Rendering](../probes/render/) and [web](../probes/web/) stay in place for reproducibility. The Library visual was rejected. The production player remains open. Blood invokes both signed music guests on macOS and the Android 14 emulator.
- Manual music navigation, bounded LRC parsing, catalogue-checked video playback, track selection and bookmark editing work through Application with synthetic data. Checked playlist edits reject stale revisions across concurrent edits, recreation and session changes. Local file verification rejects retired callbacks and preserves canonical items on relink.
- The [Dart bridge probe](migration/flutter-bridge.md) passed 100 synchronous sessions and 39 asynchronous commands on macOS. The native wire driver passes ten API fixtures, queued reattachment, cancellation and restart. Both libraries cross-compile for Android arm64 API 28 with 16 KiB segment alignment. The [debug Flutter runners](migration/flutter-shell.md#verified-debug-applications) use the reference PlaybackShell on macOS and the Android 14 emulator. Row and mini-player favorite changes work through API v1. Background resume keeps the favorite on Android. The [lifecycle tests](migration/flutter-bridge.md#lifecycle) cover writes during reconnect and shutdown. The v4 checkpoint restores favorites across cold launches on both platforms.
- [Books](../core/books.blood) validate bookmark coordinates against known chapter and layout bounds. [History](../core/history.blood) preserves retention, order, opt-out and the last sequence across process restarts.
- [Search](core/search.md) and [downloads](core/downloads.md) accept controlled host events. A host deadline settles one provider and preserves partial results. Live YTM search passed on macOS. Remote downloads remain open.
- [Journey coverage](migration/parity.md) covers stream correction and undo, audio interruptions and decoder replacement with fresh loads. Application merges progress per cut, edition or layout and protects the active cut. Music pages use indexed disc groups. Lyrics callbacks and attached clients reject stale operations. Real host retries and cross-device transport remain open.

## M2 exit evidence

- [Offline journeys](../app/offline_journey_tests.blood) combine verified downloads, seek, source loss, retry, late callbacks, restart and history privacy. [Search plans](../app/search_plan_tests.blood) filter providers and returned media before applying limits.
- [Book navigation](../app/book_navigation_tests.blood) and [episode selection](../app/episode_navigation_tests.blood) cover stale views, layout boundaries, manual season changes and explicit cut choices.
- [Client pages](../app/library_pages_tests.blood) reject stale continuations. [Playlist reconciliation](../app/playlist_sync_tests.blood) retains surviving local keys. [Merge tests](../core/playlist_merge_tests.blood) exercise 10,000 occurrences and conservative conflict rules. Host-supplied replica IDs and base revisions are still fixtures.

## M3 exit evidence

- Run `sh probes/bridge/replay.sh` for the [fixtures](../probes/bridge/fixtures/README.md). Dart checks every reply and four events from the Blood process. The transport is a controlled test harness.
- [Dense catalogue measurements](../probes/storage/MEASURE.md#dense-v4-catalogue) include 10,000 mixed items and stream associations. A favorite edit with load and rewrite took 41.453 ms median on M5. Keep checkpoints off the UI thread.
- Migration interruption tests simulate the SQL sequence. They do not inject a failure during the engine commit. Recovery UI and per-device storage measurements remain open.

## M4 exit evidence

- The reference Flutter shell drives a controlled recording through the API v1 client, native owner and v4 storage. The [packaged tests](migration/flutter-shell.md#packaged-acceptance) passed disposal with an outstanding edit, reopening, rollback and corruption refusal on both platforms.
- [Client tests](../probes/bridge/client_test.dart) cover concurrent attachment, events, malformed snapshots and retired replies. Real media and provider access remain untested. The debug host only implements favorites.

## M5 provider coverage

The [pinned catalogue](https://github.com/Vehicoule/vehicoule-plugins/blob/5e7bdd44eca1660825f5667f61e96e9dc7473852/catalog/index.json) at revision 9 lists two music guests. YTM 0.4.1 declares search and stream resolution. LRCLIB 0.3.0 declares lyrics. [Offline replay](../probes/providers/replay.sh) passed 32 checks across both published binaries on Apple Silicon. Run `sh probes/providers/replay.sh` with the pinned sibling and cached Cargo dependencies. The official runner verifies the catalogue against its pinned trust anchor at the current time, checks each artifact and replays recorded HTTP responses for search, resolution, catalogue browsing and lyrics. The catalogue expires on 2027-01-21 at 23:10:46 UTC. Refresh the pin after expiry. This test uses fresh trust state per run and does not cover rollback across launches, live HTTP or the Blood host.

Neither guest declares video or books. The [contract methods](https://github.com/Vehicoule/vehicoule-plugins/blob/5e7bdd44eca1660825f5667f61e96e9dc7473852/contract/CONTRACT.md#5-methods) include stream resolution but lack a way to retrieve a book's edition structure and content. Exercise local video and book files for decoding, reading, source loss and resume. Keep remote discovery and resolution open until compatible signed guests exist and the book content contract is defined.

### M5 checks on Apple Silicon

- Run `sh probes/providers/verify.sh self-test` for the [catalogue verifier](../probes/providers/verify.sh). The pinned CLI accepted both releases and rejected five cases on disposable copies (modified index, changed bytes, excessive size, expired index and wrong channel).
- The core and application suite passed 500 tests without cached verdicts. The 28 new tests cover [opaque provider IDs](../core/provider_refs_tests.blood), [failure handling](../app/provider_failures_tests.blood) and [lyrics](../app/provider_lyrics_tests.blood). The [registry codec](../core/provider_refs_snapshot.blood) passes ten tests for bounded deterministic snapshots, conflicts and 10,000 rows per family. The v5 checkpoint restores the registry with the stream catalogue. The application consumes a projection of LyricsOutput after host validation. Only no_match advances the provider chain on a contract error. Rate limits stop immediate playback retries. The host still owns retryAfterMs. These tests use synthetic outputs.
- Run `sh probes/media/audio.sh` on macOS 27 with the Swift SDK for the [offline audio check](../probes/media/audio.swift). AVAudioEngine rendered 88,200 stereo WAV frames, sought to frame 50,000, continued on an open file after unlink and resumed at frame 70,000 from a local copy. A one-frame offset injected in a temporary build failed the sample comparison. This exercises the OS decoder independently of Blood, hardware output and the Flutter shell.
- Run `sh probes/providers/ffi/check.sh` for the [Blood-to-C probe](../probes/providers/ffi/main.blood). Seven native tests on macOS arm64 cover slice lengths, the 256-byte echo limit, error codes and untouched buffer tails. This establishes the calling convention only. D06 still requires a measured Wasm host.
- Run `sh probes/media/books.sh` for the [macOS reader check](../probes/media/books.swift). CoreText recovered a multilingual passage from a UTF-8 byte offset after reflow at two widths. PDFKit recovered a page by index. Both checks reopen generated files after loss of the original using a local copy. The coordinates live in the probe, independently of the Blood checkpoint.

### Provider identity after restart

The [v5 measurements](../probes/storage/MEASURE.md#dense-v5-catalogue) include 10,000 media bindings. On Apple Silicon, reloading, changing one favorite and rewriting the checkpoint took 47.160 ms median. A separate SQLite migration check removed the registry column from a dense fixture and set version 4. Saving it through Blood restored version 5, preserved all stream links and created an empty registry. A duplicate binding then caused read and overwrite refusal with an unchanged main file. The dense post-edit reader also verifies a search hit with a changed title, checks the stream is unavailable before grant renewal and disables it again.

### Local media and Blood checkpoints on macOS 27

- Run `sh probes/media/local.sh`. The [Blood driver](../probes/media/local.blood) verifies both WAV copies, loses the primary path at 800 ms and resumes on the secondary with a new load. A late sample from the first decoder is rejected. A fresh process reopens SQLite and renders the remaining 700 ms from the 1300 ms checkpoint. CoreText and PDFKit check the restored UTF-8 offset and page against generated multilingual content.
- Run `sh probes/media/video.sh`. The [ProRes probe](../probes/media/video.swift) checks pixels and timestamps for 90 frames and seeks to frame 45. It loses the primary path while reading, then sends the decoded position to Blood. A fresh Blood process restores the same cut at 2667 ms, distinct from another cut at 400 ms. AVFoundation resumes the backup at frame 80. The probe uses a known constant frame rate when a decoded sample has no duration.
- These checks exercise generated local files. They use offline rendering and controlled file selection, without hardware audio, display, remote streams or platform permission prompts.

### In-process signed guests

#### Live lyrics on macOS

Run `sh probes/providers/host.sh live-lyrics` to send a fixed public track, artist and duration to LRCLIB. The command builds from pinned sources with Cargo offline, then explicitly enables the network for the probe. No credentials or library data are used. The live build rejects recorded commands and the default build has no live handler. Android remains offline.

On 2026-12-23 the Blood caller checked provider eligibility at planning and dispatch. The signed LRCLIB guest invoked the native HTTP client with its catalogue allowlist. The host retired the grant and checked the response identity. Blood applied the timed lyrics to the active load and rejected replay after load replacement. The test does not log the URL or lyrics. The host uses its fixed 15-second call deadline and the script bounds the process to 35 seconds. Per-host rate limiting, live cancellation, continuous playback and real media transfers remain untested.

#### Live YTM search and resolution on macOS

Run `sh probes/providers/host.sh live-ytm` to submit the fixed public query “Queen Bohemian Rhapsody” and resolve the first returned track. On 2026-12-23 the signed guest returned a track and at least one unexpired audio stream over HTTPS from a googlevideo.com subdomain. No stream bytes were requested. The [adapter](../probes/providers/host/src/live.rs) discards artwork and stream URLs before returning data to Blood.

The Blood coordinator initially treats every hit as unresolved. It binds the first opaque ID to a new recording in an empty test catalogue, round-trips the bindings and replays the search payload. The host allows that ID once on the same thread. Each call checks the signed catalogue and retires its own grant. Blood then disables the provider and verifies that selection fails. This is a synchronous diagnostic. It does not establish cross-provider equivalence, play the track or verify delivery after URL expiry.

#### Recorded guest calls

Run `sh probes/providers/host.sh` on macOS arm64 with cached Cargo dependencies and both pinned sibling repositories. The [driver](../probes/providers/host.sh) archives both revisions before compiling the [reference host adapter](../probes/providers/host/src/lib.rs). For offline runs, the [Blood caller](../probes/providers/main.blood) opens one native `PluginRuntime` session (`fixture_session_open`), verifying the signed catalogue once against the current clock and reusing that runtime across all Blood calls until `fixture_session_close`. Before activation, invoking either guest returns `-7` (`NotInstalled`). Blood activates LRCLIB 0.3.0, checks an eight-byte buffer (`-2`, bytes untouched) and invokes recorded lyrics on a 1 MiB buffer. Application accepts the returned timeline on the active load, ignores stale delivery on a replacement load and repeats a second warm lyrics call on the same activation.

On the same session, Blood verifies YTM is refused before activation, activates YTM 0.4.1 alongside LRCLIB and runs search and resolution. A round-tripped explicit ID binding maps one hit to a known recording; other hits remain unresolved. Blood requests resolution by the original opaque ID; the adapter checks the response ID and a nonempty list of HTTPS streams, then discards the recorded URLs. Blood then disables YTM and calls `fixture_session_deactivate`, retiring the native grant: resolution is refused (`-7`) while LRCLIB remains warm on the same runtime. Reactivating YTM on the same session restores resolution. The [search tests](../app/provider_search_tests.blood) cover stale responses, mixed media, conflicting kinds, malformed output and partial failure. The core and application suite passed 521 tests without cached verdicts.

### Android offline media

The media diagnostic requires Android API 30 or later for exclusive rename. Other APKs keep their existing minimum. Build with `sh probes/media/android.sh` using the Android SDK, NDK and debug keystore listed below. Install `probes/media/.blood/device/media.apk` and launch `org.vehicoule.mediacheck`. On the Android 14 arm64 emulator, [BookCheck](../probes/media/android/BookCheck.java) saved the UTF-8 byte offset and PDF page through [Blood](../probes/media/android.blood) before deleting the original files. New sessions restored the coordinates from separate SQLite v5 databases. StaticLayout recovered the passage at two widths and PdfRenderer reproduced the original page pixels from the copy. The test uses generated files and reopens the databases within one process. It does not exercise a remote book provider or the Flutter reader.

All five checks passed on two launches on Android 14. [Offline publication](core/downloads.md#android-media-diagnostic) drives the Blood [Download](../probes/media/publication.blood) state machine over JNI for every generated copy and refusal test: completed-but-unverified copies and failed, revoked or colliding publications never resolve a playable source in the Blood catalog, while verified copies resolve the expected download source before the decoder or reader reopens them. The [JNI worker](../probes/media/android/check.c) keeps one Blood seek pending through a synchronous decoder callback. Audio confirms the first decoded PCM frame and video confirms the first validated presentation timestamp at or after the target. Blood rejects late samples and pauses before saving. A separate controlled interruption throws before confirmation, leaves no database and releases the handle. A subsequent request for 900 ms confirms and restores 897 ms.

The same APK passed [audio recovery](../probes/media/android/AudioCheck.java) on two launches. MediaExtractor and MediaCodec decoded a two-second stereo WAV at 44.1 kHz. After deleting the original, a new Blood session restored 800 ms from SQLite. The copy started at frame 35,280 and every remaining sample matched the generated signal within two PCM units. The probe checks decoding without sending sound to an output device.

[Video recovery](../probes/media/android/VideoCheck.java) passed twice in the same suite. The Android 14 emulator encoded 30 AVC frames at 10 fps, saved the cut position through Blood, deleted the original and decoded the copy. A second decode used the restored 1,000 ms seek target. The test verifies presentation times and pixel content from frame 10 through frame 29. It exercises local decoding without displaying a video surface in Flutter.

### Android provider check

Run `sh probes/providers/device.sh` on macOS with the Android 36 SDK, build tools 36.0.0, NDK 30.0.16248370, a JDK, the standard Android debug keystore and the Rust arm64 Android target. The [builder](../probes/providers/device.sh) produces `probes/providers/.blood/device/provider.apk`. Install it on an arm64 emulator and launch Vehicoule Provider Check (`org.vehicoule.providercheck`). A worker thread calls the same Blood entry point as the macOS probe through JNI. Nonzero Blood results or runtime traps fail the check. The Android 14 emulator reported PASS for reusable LRCLIB and YTM sessions across 18 runs in three fresh launches. The [manifest](../probes/providers/device/AndroidManifest.xml) requests no permissions. The [cross-build](../probes/providers/android.sh) also checks Bionic, the exported adapter entry points (`fixture_invoke` and `fixture_session_*`) and 16 KiB segment alignment.

The adapter embeds public trust data, the two signed Wasm releases and recorded HTTP responses from the pinned archive. Each Blood scenario verifies the catalogue once and reuses one `PluginRuntime` across LRCLIB and YTM calls, deactivation, slot isolation and reactivation. Both platforms use controlled queries and recorded grants. Live Android HTTP, persisted trust state across launches, cancellation during pure Wasm computation and Flutter playback remain open. The debug APK includes test fixtures and is unsuitable for distribution.

The [macOS release measurement](../probes/providers/MEASURE.md) passed ABI checks and 24 timed processes. Median YTM search took 6.751 ms with recorded HTTP and a fresh runtime. The first library load took 217.221 ms separately. The [Android measurements](../probes/providers/MEASURE.md#android-14-emulator-arm64) cover 18 complete offline runs across three fresh processes with the reusable session.

Run `sh probes/providers/host.sh` for 18 Rust host tests followed by the Blood scenario. Reduced memory and fuel budgets reject activation; an intermediate fuel cap (`250,000`) allows LRCLIB manifest bootstrap and times out mid-call during `lyrics` execution while leaving the slot and grant intact. LRCLIB recovers after policy denial, 429, 503 and malformed responses. The session C ABI test exercises runtime reuse, slot isolation, deactivation refusal and reactivation. Recreating the runtime with persisted trust restores activation and refuses missing or corrupt state. This restart is simulated within one process.

The [cancellation tests](../probes/providers/host/src/cancellation.rs) exercise the pinned runtime directly. A cancelled call is refused before execution and the grant remains usable. Disabling LRCLIB or retiring its grant while a recorded HTTP response is held back causes the host to reject the result. Reactivation restores service. The fixture transport has no per-call token. Cancellation during live I/O and pure Wasm computation remains unverified.

The [release suite](../probes/providers/MEASURE.md#one-lrclib-activation-on-macos) adds a timing test. Repeated signed LRCLIB calls use a single activation with independent transports. The Rust host recovers after no match and policy denial without replacing the grant.

## Next

1. Exercise local discovery and source resolution for video and books. Connect decoder callbacks to real-time playback controls and platform interruptions. D06 still needs cancellation during pure Wasm computation, wall-clock deadlines without HTTP and persisted trust across Blood launches. Keep the trust code, contract and kernel in the sibling.
2. Keep the [journey table](migration/parity.md) current. Provider execution, real media and grant verification belong to M5. Sync transport remains open under D22.
3. Keep the rendering and web probes frozen until M7.

Use [verification commands](../CONTRIBUTING.md#find-the-relevant-test) and update this handoff when evidence changes.
