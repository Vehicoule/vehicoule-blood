# Music media gaps in M6

Traced production routes for lyrics sync and downloads across the Flutter Blood host, the Rust reference, and the Blood core/application. Companion tests: [blood_media_paths_test.dart](../../../vehicoule/apps/flutter/test/blood_media_paths_test.dart) (41 tests, including 6 new lyrics-projection cases), [blood_host_local_audio_test.dart](../../../vehicoule/apps/flutter/test/blood_host_local_audio_test.dart) (3), [blood_local_audio_import_test.dart](../../../vehicoule/apps/flutter/test/blood_local_audio_import_test.dart) (53) and [blood_audio_local_playback_test.dart](../../../vehicoule/apps/flutter/test/blood_audio_local_playback_test.dart) (6), all passing offline. See [offline-sources.md](offline-sources.md) for the local-file and provider-transfer boundary analysis.

## Lyrics sync

| Layer | Route | Status |
| --- | --- | --- |
| Flutter Blood host | `PlaybackShell.readLyrics` → `_BloodPlaybackApi.fetchLyrics` → `BloodProviderAdapter.lyrics` (LRCLIB) → `BridgeClient.projectLyrics` (API v1 `lyrics.project`) for the active matching load → `LyricsResult` | Working. Synced/plain text is bounded by the host, then projected through Blood core's load-scoped `LyricsProjection` while its track is playing; without an active matching load the bounded provider text is returned directly. Covered by [blood_media_paths_test.dart](../../../vehicoule/apps/flutter/test/blood_media_paths_test.dart) and [blood_host_test.dart](../../../vehicoule/apps/flutter/test/blood_host_test.dart). |
| Rust reference | `vehicoule-desktop/src/lib.rs:273` `fetch_lyrics` → `catalog.lyrics_for_item` → `ProviderGateway.lyrics` trait ([gateway.rs:97](../../../vehicoule/crates/vehicoule-core/src/gateway.rs:97)) | Working. Returns `(String, LyricsOutput)`. |
| Blood core | `Lyrics` timeline ([core/lyrics.blood](../../core/lyrics.blood)), bounded LRC parser `Lyrics.parse_lrc` ([core/lrc.blood](../../core/lrc.blood)) | Working. Word-level sync, offset shifting, language tags. |
| Blood app | `LyricsCoordinator` ([app/lyrics_request.blood](../../app/lyrics_request.blood)), `Application.receive_provider_lyrics` ([app/provider_lyrics.blood](../../app/provider_lyrics.blood)), `Application.set_lyrics` ([app/lyrics.blood](../../app/lyrics.blood)) | Working. Multi-provider fallback chain, stale-load fencing, load-scoped application. |

### Findings (prioritized)

1. **P1 — Addressed: Flutter host now projects lyrics through Blood core when playing.** `fetchLyrics` still obtains provider text directly, but for the active matching load it sends bounded chunks through API v1 `lyrics.project` (`BridgeClient.projectLyrics`), applying the core `LyricsProjection` with load fencing and `Lyrics.parse_lrc` parsing; a rejected synced payload falls back to plain and stale-load refusals surface `unavailable`. When no active load matches the requested track, the bounded provider text is returned without projection. Enhanced-LRC word timing is now rendered by Flutter (`lyrics_timing.dart`/`lyrics_pane.dart`).

2. **Source bounds.** Flutter independently validates plain and synced text
   before handing it to the player. It rejects blank variants, more than
   262,144 UTF-8 bytes or more than 4,096 lines. The other variant remains
   available. The active-load projection path now also enforces the core's bounds and parsing.

3. **P2 — Resolved: word-level sync rendered in Flutter.** `lyrics_timing.dart` parses bounded enhanced-LRC `<mm:ss.xx>`/`<mm:ss.xxx>` word timestamps and shifts offsets; `lyrics_pane.dart` highlights past, active and upcoming words on the active line with plain-text fallback and no per-tick rebuild. Visual screenshot approval is still pending on device/renderer.

4. **P2 — No lyrics caching at the host level.** The Flutter `PlaybackShell` caches per-track in Dart, but the host itself has no cache. Every pane open re-calls the provider. The Blood core's `Application.lyrics` stores the timeline on the active load.

6. **P3 — `lyricsSearch` (reverse lyric lookup) not exposed through `fetchLyrics`.** The provider adapter supports `lyricsSearch` (YTM capability), and the search backend uses it, but the lyrics pane has no "find tracks by lyric line" entry point through the playback API.

## Downloads

| Layer | Route | Status |
| --- | --- | --- |
| Flutter Blood host | Provider downloads: `PlayerActionsController` / `DownloadsFlow` → `_BloodPlayerActionsGateway` and `_BloodPlaybackApi.offlinePage`/`manageDownload` → `BloodDownloadClient` (native methods/events) + `BridgeClient.download.*` + durable `downloads_catalog.json`. Local audio: `LocalAudioPicker`/`BloodLocalFolderPicker` (folders + scan events) → shared verified `OfflineStore` publish with SHA-256 dedup → local audio catalog v2 + `local_folders_catalog.json` → `localTracks`/`localFolders`, plus `local_file.*` registration/restore. Playback prefers published download/local copies through `LocalAudioPort.playLocal`. | Working (synthetic tests). Cold start restores host-re-verified published copies via `download.restore`; expired partials are cleaned and listed as retryable failures; a missing/revoked copy falls back to the remote stream when a provider identity exists. |
| Native adapters (macOS/Android) | `org.vehicoule/blood_downloads` + `org.vehicoule/blood_download_events`: native `vcp_resolve_playback_url`, Range resume with restart fallback, streaming SHA-256, re-hash and exclusive publication to `offline-v1/files/<sourceId>.bin`, sidecar metadata, cold-start reconciliation. | Working (loopback/JVM tests only; real provider session handle and on-device publication untested). |
| Rust reference | `vehicoule-core/src/downloads.rs` `DownloadManager` — `offline_page()`, `manage_download()`, `DownloadParams`, SHA-256 verification, resumable chunked transfers over `vehicoule-egress` | Working. Full implementation with `OfflineAction` (Cancel/Retry/Remove), `OfflineEntry`, `OfflineActionOutcome`. Exposed via `vehicoule-ffi` (`FfiDownloadParams`, `FfiOfflineEntry`, `FfiOfflineAction`). |
| Blood core | `Download` pure state machine ([core/downloads.blood](../../core/downloads.blood)) — phases `Idle/Active/Paused/Verifying/Published/Cancelled/Failed/Revoked`, `DownloadError.Unsupported`, attempt fencing, `Source.Download` only after verified publication | Working. No I/O; host feeds events. |
| Blood app | `DownloadCoordinator` ([app/download_coordinator.blood](../../app/download_coordinator.blood)) + session-local `download.*` API v1 ([app/wire_downloads.blood](../../app/wire_downloads.blood)); cross-domain offline journey tests ([app/offline_journey_tests.blood](../../app/offline_journey_tests.blood)) | Working. 9 ops with host-minted job/source IDs, revision-fenced list pages, ordered event pump and restore of verified copies. |
| Blood bridge / API v1 | `BridgeClient` ([blood_client.dart](../../../vehicoule/apps/flutter/lib/blood/blood_client.dart)) | `download.start/list/pause/resume/cancel/retry/remove/event/restore` and typed SDK methods are implemented; `lyrics.project` covers load-scoped lyrics. |

### Findings (prioritized)

1. **P0 — Resolved (synthetic): provider downloads wired under D64.** The pinned contract still has no trusted length, digest, ETag or request headers, so the native host measures size and SHA-256 while streaming, re-verifies the staging file, and publishes atomically; stream URLs remain native-only. Remaining limits: no provider-side digest (malicious provider over HTTPS accepted for v1), close-delimited responses and segmented streams not reliably detectable before transfer, and no on-device verification yet. See [provider-downloads-design.md](provider-downloads-design.md) and [offline-sources.md](offline-sources.md).

2. **P0 — Resolved: download API v1 ops added.** `BridgeClient` now exposes typed `download.*` operations and validators (`download.start`, `list`, `pause`, `resume`, `cancel`, `retry`, `remove`, `event`, `restore`), covered by Blood wire tests, Dart SDK scripted tests and Flutter host tests.

3. **P1 — Resolved: host event pump.** Native events are validated by `download_client.dart`, pumped per job in order through `download.event` to the Blood coordinator, progress-throttled, and fenced by attempt/identity; terminal transitions persist and refresh the UI.

4. **P1 — Resolved: verified-copy publication.** Native publication writes `offline-v1/files/<sourceId>.bin`; Blood links `Source.Download` on `Verified` or `download.restore`, and the host catalog maps published copies to `playLocal(localFileId: sourceId)`.

5. **P2 — Resolved: `OfflineEntry`/`OfflinePage` populated.** `offlinePage` maps the durable download catalog to Pigeon entries for the Downloads UI; `manageDownload` maps cancel/retry/remove onto the host flows.

6. **P3 — Resolved: `downloadId` origin stamping.** Offline entries carry `downloadId: jobId` on the mapped track so the Downloads flow treats a verified copy as its exclusive playback origin.

7. **Remaining UI/device gaps.** Pause/resume are exposed on the host API but no Pigeon `OfflineAction` exists yet; `offlinePage` reads the durable host catalog rather than `download.list`; a missing published copy detected during playback revokes the host catalog entry but the live Blood registration stays linked until removal or restart; device-level provider resolution and real media downloads are untested.

## Summary

| Gap | Priority | Status / blocking |
| --- | --- | --- |
| Provider downloads: native transfer, SHA-256 publish, API v1 `download.*`, host pump, Downloads UI and playback | P0 | Resolved with synthetic tests (D64); contract trusted digest/ETag, segmented streams and device verification remain open |
| Provider download contract limits (no trusted length/digest/ETag/headers; URLs native-only) | P1 | Contract v2 decision in sibling repo; v1 accepts host-measured digests |
| Local audio imports: single-file and folder imports wired on Blood host (D65); physical pickers/grants/audio untested | P1 | Physical device verification; per-copy removal UI; cold verify needs manifest |
| Lyrics: Flutter projects active-load text through Blood core and renders word-level timing | Resolved (synthetic) | Visual screenshot approval pending |
| Local verified copies / downloads: host catalogs plus session `local_file.*` API v1 | Resolved (synthetic) | `local_file.*` best-effort on older servers; `listLocalFiles`/`removeLocalFile` unused by host |
