# Offline sources and local playback in M6

Read-only trace of offline transfer and local playback across the pinned plugin contract, the Blood core/application, the provider host and Dart SDK, and the Flutter product host. Companion to [music-media-gaps.md](music-media-gaps.md) (lyrics and download wiring gaps). No network, playback, device or download was exercised for this document; all evidence is source inspection plus the offline test suites cited below. The addendum at the end records the subsequent Flutter host wiring for user-picked local files and lyrics projection.

## Addendum: local audio and lyrics wiring (2026-12-24)

The Flutter Blood host now wires the one content class the pinned contract supports end to end, still with synthetic files and offline tests only:

- Native import: macOS [MainFlutterWindow.swift](../../../vehicoule/apps/flutter/macos/Runner/MainFlutterWindow.swift) and Android [BloodLocalAudio.kt](../../../vehicoule/apps/flutter/android/app/src/main/kotlin/org/vehicoule/flutter/BloodLocalAudio.kt) expose `org.vehicoule/blood_local_audio` `pickAudio`, validate the selected audio with AVFoundation / `MediaExtractor` + `MediaMetadataRetriever`, copy in bounded chunks off the main thread into `offline-v1/incoming/<uuid>.part` (256 MiB cap), and compute SHA-256 natively. Only a metadata map crosses back; no external path or URL is returned.
- Dart picker and wiring: [local_audio_import.dart](../../../vehicoule/apps/flutter/lib/blood/local_audio_import.dart) validates the reply and staged file; [main.dart](../../../vehicoule/apps/flutter/lib/main.dart) wraps the Blood app in `LocalAudioImportScope` so both existing pickers route through it. [blood_host.dart](../../../vehicoule/apps/flutter/lib/blood/blood_host.dart) imports each pick through `OfflineStore` (`waitForTerminal`), publishes to `offline-v1/files/<fileId>.bin`, stores durable metadata in `local_audio_catalog.json`, lists imports through `localTracks`, and plays them only through `LocalAudioPort.playLocal` with the canonical `localFileId`.
- Native playback: both native audio bridges accept `localFileId` and resolve it strictly to an owned regular file under `offline-v1/files/<fileId>.bin`, rejecting traversal, symlinks, missing files and non-owners with no provider fallback. Remote playback paths are unchanged.
- Lyrics: API v1 `lyrics.project` plus `BridgeClient.projectLyrics` stream bounded lyrics chunks into the load-scoped Blood `LyricsProjection`; `_BloodPlaybackApi.fetchLyrics` projects fetched provider text only while that track is the active music load, and falls back to the bounded provider text when no active load exists.
- Verified offline: Flutter `blood_local_audio_import_test.dart` (53), `blood_audio_local_playback_test.dart` (6), `blood_host_local_audio_test.dart` (3), `blood_media_paths_test.dart` (41, 6 new projection tests), `blood_offline_store_test.dart` (41); macOS `RunnerTests.swift` 20/20 including 14 new import/resolve tests; Android `BloodLocalAudioTest.kt` 7 new tests plus 18 existing audio tests; Blood `app/wire_lyrics_tests.blood`, `probes/bridge/wire_lyrics_tests.blood` and `probes/bridge/lyrics_project_test.dart` (16 scenarios). No physical device picker, audible local playback, or OS permission prompt was exercised.

Remaining for this class: folder imports still use the legacy Pigeon `AudioImportApi` (not attached in Blood mode), Blood core `LocalFiles`/`Source.File` catalog linkage is not exposed over API v1 (the Flutter host keeps local metadata and file IDs), and the Downloads page still has no provider transfer jobs.

## Question

Which genuine user-authorized content can support offline transfer with all five properties: trusted length, trusted digest, stable identity, resume, and playback?

## Pinned contract constraints

Pinned sibling: `vehicoule-plugins` at `5e7bdd44eca1660825f5667f61e96e9dc7473852` (verified with `git rev-parse HEAD`), contract v1 wire `1.1`, catalog revision 9 (expires 2027-01-21T23:10:46Z).

| Constraint | Source | Consequence for offline transfer |
| --- | --- | --- |
| No download, fetch or offline method exists. Methods are `manifest`, `search`, `candidates`, `resolve`, `lyrics`, `lyricsSearch`, `warmUp`, `catalogHome/Album/Artist/Playlist`. | [CONTRACT.md §5](../../../vehicoule-plugins/contract/CONTRACT.md) | A guest can never transfer bytes. Every byte must move through host-mediated I/O outside the guest contract. |
| `resolve` streams carry `url` (HTTPS, syntax-checked only), `mime`, `codec?`, `bitrate?`, `expiresAt?`, `contentLength?`, `itag?`, `isProgressive?`. No digest field. No request headers in v1. | [common.schema.json](../../../vehicoule-plugins/contract/schemas/common.schema.json) `stream`, [CONTRACT.md §5](../../../vehicoule-plugins/contract/CONTRACT.md) | `contentLength` is optional and guest-supplied: untrusted. There is no way to obtain a trusted digest or a resumption validator (ETag) from the contract. |
| "Stream URLs returned by `resolve` are syntax-checked by the schema only; the host and player enforce the same egress policy at runtime." | [CONTRACT.md §2](../../../vehicoule-plugins/contract/CONTRACT.md) | URLs are ephemeral grants, not stable identities. `expiresAt` bounds their lifetime. |
| Catalog revision 9 publishes YTM 0.4.1 (`search`, `candidates`, `resolve-stream`, `lyrics-search`, `catalog`; music) and LRCLIB 0.3.0 (`lyrics`; music). | [catalog/index.json](../../../vehicoule-plugins/catalog/index.json) | No signed guest declares video, books, or any offline capability. Nothing in the pinned set can authorize a transfer. |

## Content classes against the five properties

| Content class | User authorization | Trusted length | Trusted digest | Stable identity | Resume | Playback | Verdict |
| --- | --- | --- | --- | --- | --- | --- | --- |
| User-picked local files (document picker / SAF) | Explicit pick grant | Host-computed at import | Host-computed at import | Host-minted file ID → `Source.File(id)` | N/A (already local) | Decoder opens verified handle | **Supported and wired in the Flutter host (synthetic tests only).** The only class that satisfies all five today. |
| Host-mediated transfer of a user-saved recording | Explicit user save action | Host-measured during transfer | Host-computed during transfer, re-verified on reopen | Host-minted job/source ID → `Source.Download(id)` after verified publication | Yes, with host-side partial validation | Decoder opens published copy | **Model complete, adapter missing.** Blood state machines and the Flutter `OfflineStore` exist; no component can currently obtain bytes (see below). |
| Provider stream URLs from `resolve` | No per-byte user authorization; URL is a transient grant | No (`contentLength` untrusted, optional) | No field exists | No (expiring URL) | No contract semantics | Native audio hosts only | **Not supported by the pinned contract.** Achieving any property would require inventing provider capabilities, which is out of scope. |

## Layer trace

### Blood core and application

- [core/downloads.blood](../../core/downloads.blood:53) — pure `Download` state machine. Phases `Idle/Active/Paused/Verifying/Published/Cancelled/Failed/Revoked`; every callback is fenced by `DownloadAttempt { job, serial }`; resume mints a fresh serial (D34); `Source.Download(source_id)` exists only after `Verified` → `Published` (D31); [`Download.update`](../../core/downloads.blood:181) links the source into the `Catalog` and fails `SourceConflict` when the source is already owned. Performs no I/O; the host feeds events.
- [app/download_coordinator.blood](../../app/download_coordinator.blood:69) — `DownloadCoordinator` registers many jobs against one device catalog. Session-scoped `DownloadTicket` (callbacks expire after restart, D59); single-use job and source identities per session (D34); one job per item; bounded unfinished jobs; [`verified_copy`](../../app/download_coordinator.blood:275) additionally requires the catalog link, so publication alone is not visibility (D31). In memory only.
- [app/local_files.blood](../../app/local_files.blood) — `LocalFiles` verification registry for user-picked files. The host owns the file handle, identity proof and grant checks; [`verified`](../../app/local_files.blood:39) links `Source.File(id)`; stale verifications are refused; `revoke` unlinks. 
- [docs/core/downloads.md](../core/downloads.md) states the boundary explicitly: API v1 still lacks `download.*` commands and provider content has no authorized byte source. The adapter owns transfer cancellation, resumption validators, cleanup, storage quotas, durable recovery and access checks. Resume requires the adapter to verify the remote object still matches the partial copy; on mismatch the partial is discarded and a fresh job starts. The Flutter Blood host's `OfflineStore` path covers user-picked local files only.

### Provider host and Dart SDK

- [probes/providers/host/src/lib.rs](../../probes/providers/host/src/lib.rs:351) — the recorded-fixture adapter validates `resolve` output (ID match, non-empty streams, HTTPS) then discards the URLs: "Recorded URLs are transient. Return only the identity to Blood." The [live adapter](../../probes/providers/host/src/live.rs:19) checks eligibility (HTTPS, `*.googlevideo.com`, unexpired) and likewise returns no URL to Blood.
- [sdk/lib/src/provider_client.dart](../../../vehicoule-blood/sdk/lib/src/provider_client.dart:354) — `vcp_resolve` crosses FFI as sanitized `ProviderStreamResult` (`id`, `pluginId`, `streamCount`, `mimeType`, `bitrateKbps?`, `expiresAt?`): no URL, no `contentLength`. `vcp_resolve_playback_url` is [intentionally not bound in Dart](../../../vehicoule-blood/sdk/lib/src/provider_client.dart:966) so raw stream URLs remain inside native platform audio hosts.
- [probes/providers/host/src/sdk_ffi.rs](../../probes/providers/host/src/sdk_ffi.rs:2556) — `vcp_resolve_playback_url` is the native-only (Kotlin/Swift) resolver. It returns `{url, mime, bitrate_kbps, expires_at, headers}` with `headers` always empty in v1, selecting the best `audio/*` stream by MIME priority and bitrate. No length or digest crosses.

Consequence: on the Blood stack, no component — Blood, Dart, or the provider host session API — ever possesses a fetchable URL, a trusted length, or a digest for provider content. A transfer adapter cannot be built from these interfaces without changing the trust boundary, which this task does not do.

### Flutter product host

- [lib/blood/offline_store.dart](../../../vehicoule/apps/flutter/lib/blood/offline_store.dart:136) — `OfflineStore`, a complete device-local transfer adapter shell. The host injects every byte through `OfflineTransferRequest.bytes` ([line 54](../../../vehicoule/apps/flutter/lib/blood/offline_store.dart:54)); the store performs no network access and never persists URLs or credentials. It enforces host-supplied `expectedBytes` and `expectedSha256Hex`, fences every chunk and callback by attempt serial, supports pause/resume with optional `expectedPartialSha256Hex` pre-append verification ([`resumeTransfer`](../../../vehicoule/apps/flutter/lib/blood/offline_store.dart:326); mismatch discards the partial and restarts from zero), verifies SHA-256 before atomic rename into `files/` ([`_verifyAndPublish`](../../../vehicoule/apps/flutter/lib/blood/offline_store.dart:519)), keeps a durable `manifest.json` (tmp+rename), and reconciles interrupted jobs to resumable `paused` on [open](../../../vehicoule/apps/flutter/lib/blood/offline_store.dart:200). Quota and per-file caps are enforced. **Wired for user-picked local audio through `BloodCoreHost.importLocalAudio` and `waitForTerminal`; provider download jobs still have no byte source.**
- [lib/blood/blood_playback_api.dart](../../../vehicoule/apps/flutter/lib/blood/blood_playback_api.dart:649) — `localTracks` lists verified local imports from the host catalog; `localFolders` still returns an empty page; [`offlinePage`](../../../vehicoule/apps/flutter/lib/blood/blood_playback_api.dart:661) returns `OfflinePage(items: [])` and [`manageDownload`](../../../vehicoule/apps/flutter/lib/blood/blood_playback_api.dart:667) returns `PlaybackProblem.unavailable` because no provider transfer exists. Revision fencing works on all four.
- [lib/downloads/downloads_flow.dart](../../../vehicoule/apps/flutter/lib/downloads/downloads_flow.dart) and the Pigeon `OfflineEntry`/`OfflinePage`/`OfflineAction` models ([pigeons/playback.dart](../../../vehicoule/apps/flutter/pigeons/playback.dart:294)) — the Downloads UI is fully built and tested against mock channels but never populated by the Blood host.
- Android [MainActivity.kt](../../../vehicoule/apps/flutter/android/app/src/main/kotlin/org/vehicoule/flutter/MainActivity.kt:428) — `AudioImportApi` (pickAudio/pickFolder/rescanFolder), `CatalogBridge` (startTrackDownload etc.) and the other Rust-host bridges attach only when `!isBloodMode`. In Blood mode `BloodAudioBridge` and the dedicated `org.vehicoule/blood_local_audio` channel attach; macOS registers the same dedicated channel in `MainFlutterWindow.swift`.
- Android [BloodAudioBridge.kt](../../../vehicoule/apps/flutter/android/app/src/main/kotlin/org/vehicoule/flutter/BloodAudioBridge.kt:167) and macOS [MainFlutterWindow.swift](../../../vehicoule/apps/flutter/macos/Runner/MainFlutterWindow.swift) — Media3 ExoPlayer / AVAudioEngine playback for Blood mode. Security invariant: raw playback URLs are resolved exclusively inside native code and never cross into Dart. A `localFileId` selects a verified, owned regular file under `offline-v1/files/<id>.bin` with no remote fallback; remote playback is unchanged.

### Rust reference (old architecture, for contrast)

[vehicoule-core/src/downloads.rs](../../../vehicoule/crates/vehicoule-core/src/downloads.rs) — `DownloadManager` transfers strictly over `vehicoule-egress` `EgressRangeStream` with range-resume, computes SHA-256 during streaming, stores it in the durable record, and re-verifies on reopen; `download_saved_track` resolves a saved track's stream through the provider gateway under an active grant. This is the reference implementation of the "host-mediated transfer" class. Its prerequisites — egress grants, range-request validators, and a gateway that hands URLs to the transfer layer — have no equivalent on the Blood side, where URLs are deliberately confined to native audio hosts.

## Integration boundaries

For the two supported classes, the seams where an implementation would plug in, in dependency order:

1. **Authorization and identity (host).** The host mints job ID, source ID and item binding, and supplies `expectedBytes`/`expectedSha256Hex` to the store or begins a `LocalFiles` verification. For local files these are host-computed at import. For provider content the pinned contract supplies neither value; a host-computed digest is only possible after bytes are received, which inverts the verify-before-publish order the `Download` machine requires. This inversion is unresolved and is the central blocker for class 2.
2. **Byte source (host adapter).** `OfflineStore.startTransfer`/`resumeTransfer` accept a `Stream<List<int>>`; the Blood `Download` machine accepts `Progress`/`Complete`/`Verified`/`Failed`/`Revoked` events tagged with the current attempt. The adapter owns cancellation, quotas, cleanup and durable recovery. No adapter exists that lawfully obtains provider bytes on the Blood stack (see trace above).
3. **Publication (Blood core).** `Download.update` with `Verified` links `Source.Download(source_id)` into the device `Catalog`; `LocalFiles.verified` links `Source.File(id)`. Conflicts fail with `SourceConflict` and preserve the existing owner.
4. **Wire exposure (API v1).** The 28-operation API v1 has no `download.*` or `offline.*` commands ([music-media-gaps.md](music-media-gaps.md) finding P0). Flutter cannot observe or control jobs until these exist.
5. **Playback source selection (native audio host).** `BloodAudioBridge` now accepts a `localFileId` for verified copies (`LocalAudioPort.playLocal` / native `play`) and otherwise keeps the remote-stream path. The native side still checks file ownership and regular-file shape; it does not re-hash bytes at play time.

## Test seams

Existing, all offline and synthetic:

- `flutter test --no-pub test/blood_offline_store_test.dart` — 41 tests, including `waitForTerminal` completion, failure and close paths plus attempt fencing, pause/resume, partial-digest mismatch restart, digest and size refusal, quota, duplicate/conflict handling, restart reconciliation, manifest persistence (asserts no URLs or credentials), and close behavior.
- `flutter test --no-pub test/blood_host_local_audio_test.dart` — imports staged audio through `OfflineStore`, lists it via `localTracks`, plays it through `LocalAudioPort` without remote fallback, survives a cold restart, and refuses digest mismatch or missing staging files.
- `blood test` on [core/downloads_tests.blood](../../core/downloads_tests.blood) and [app/download_coordinator_tests.blood](../../app/download_coordinator_tests.blood) — state-machine transitions, stale-attempt and cross-job fencing, identity single-use, bounds.
- [app/offline_journey_tests.blood](../../app/offline_journey_tests.blood) — verified download plays, falls back to stream on file loss, stale callbacks ignored, restart and history privacy.
- [probes/media/publication.blood](../../probes/media/publication.blood) over JNI — completed-but-unverified copies never resolve; refused publications never publish; exclusive rename publishes.
- [probes/media/fallback.blood](../../probes/media/fallback.blood) — loopback HTTP `Range` resume with SHA-256 verification, transient failure fallback to `.Stream`, grant renewal before stream resolution after restart. Loopback only; no remote CDN.
- [probes/media/local.blood](../../probes/media/local.blood) and [relink.blood](../../probes/media/relink.blood) — `app.LocalFiles` verification, permission revocation (`chmod 0000`), stale-verification refusal, relink under a fresh handle, backup-copy fallback on a new load.

Seams a future implementation should target, each testable with synthetic bytes and loopback servers only:

- Host-computed length/digest at import for user-picked files, fed through `LocalFiles.begin`/`verified`.
- `OfflineStore` wired to a synthetic byte stream while `DownloadCoordinator` consumes the matching event sequence; assert both state machines agree on phase per attempt.
- API v1 `download.*` commands replayed through [probes/bridge/replay.sh](../../probes/bridge/replay.sh) fixtures before any Flutter wiring.
- Native audio bridge local-source playback from a verified copy after original-file deletion, mirroring the existing macOS/Android media probes.

## Gaps and non-goals

- Class 2 (host-mediated transfer of provider content) is blocked at the trust boundary: the pinned contract provides no trusted length, no digest, no resumption validator, and the Blood stack deliberately confines stream URLs to native audio hosts. Closing this gap requires a contract and host decision, not an adapter.
- Class 1 (user-picked local files) is wired in the Flutter Blood host for single-file audio imports (native picker → `LocalAudioPicker` → `OfflineStore` → durable local catalog → `LocalAudioPort.playLocal`). Folder imports still use the legacy Pigeon `AudioImportApi`. Blood core `LocalFiles`/`Source.File` catalog linkage is not exposed over API v1; the host keeps the verified file ID and track metadata itself.
- The Downloads UI and Pigeon offline models exist but are still unreachable on the Blood host (no API v1 download ops, no provider byte source).
- This document does not fetch music, propose workarounds for provider restrictions, modify trust state, or invent provider capabilities. Real downloads, devices and playback remain untested here by design.
