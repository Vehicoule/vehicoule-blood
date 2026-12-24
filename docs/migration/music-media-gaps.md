# Music media gaps in M6

Traced production routes for lyrics sync and downloads across the Flutter Blood host, the Rust reference, and the Blood core/application. Companion test: [blood_media_paths_test.dart](../../../vehicoule/apps/flutter/test/blood_media_paths_test.dart) (35 tests, all passing offline).

## Lyrics sync

| Layer | Route | Status |
| --- | --- | --- |
| Flutter Blood host | `PlaybackShell.readLyrics` → `_BloodPlaybackApi.fetchLyrics` ([blood_playback_api.dart:540](../../../vehicoule/apps/flutter/lib/blood/blood_playback_api.dart:540)) → `BloodProviderAdapter.lyrics` (LRCLIB) → `LyricsResult` status mapping | Working. Covered by [blood_media_paths_test.dart](../../../vehicoule/apps/flutter/test/blood_media_paths_test.dart) and [blood_host_test.dart](../../../vehicoule/apps/flutter/test/blood_host_test.dart). |
| Rust reference | `vehicoule-desktop/src/lib.rs:273` `fetch_lyrics` → `catalog.lyrics_for_item` → `ProviderGateway.lyrics` trait ([gateway.rs:97](../../../vehicoule/crates/vehicoule-core/src/gateway.rs:97)) | Working. Returns `(String, LyricsOutput)`. |
| Blood core | `Lyrics` timeline ([core/lyrics.blood](../../core/lyrics.blood)), bounded LRC parser `Lyrics.parse_lrc` ([core/lrc.blood](../../core/lrc.blood)) | Working. Word-level sync, offset shifting, language tags. |
| Blood app | `LyricsCoordinator` ([app/lyrics_request.blood](../../app/lyrics_request.blood)), `Application.receive_provider_lyrics` ([app/provider_lyrics.blood](../../app/provider_lyrics.blood)), `Application.set_lyrics` ([app/lyrics.blood](../../app/lyrics.blood)) | Working. Multi-provider fallback chain, stale-load fencing, load-scoped application. |

### Findings (prioritized)

1. **P1 — Flutter host bypasses the Blood lyrics pipeline entirely.** `fetchLyrics` calls the provider adapter directly and maps `ProviderLyricsResult` to `LyricsResult` inline. It never touches `LyricsCoordinator`, `receive_provider_lyrics`, `Lyrics.parse_lrc`, or `Application.set_lyrics`. The Blood core's multi-provider fallback chain, stale-load fencing, word-level sync parsing, and load-scoped application are all dead code from Flutter's perspective. The Flutter host re-implements a subset of this logic (status mapping) without the core's guarantees.

2. **Source bounds.** Flutter independently validates plain and synced text
   before handing it to the player. It rejects blank variants, more than
   262,144 UTF-8 bytes or more than 4,096 lines. The other variant remains
   available. Full timestamp and word parsing still differ from the core.

3. **P2 — No word-level sync surfaced to Flutter.** `ProviderLyricsResult.hasWordSync` is parsed but never used by `fetchLyrics`. The Blood core parses enhanced-LRC `<mm:ss.xx>` word tags into `LyricWord` entries; the Flutter `SyncedLyricsView` only renders line-level timing.

4. **P2 — No lyrics caching at the host level.** The Flutter `PlaybackShell` caches per-track in Dart, but the host itself has no cache. Every pane open re-calls the provider. The Blood core's `Application.lyrics` stores the timeline on the active load.

6. **P3 — `lyricsSearch` (reverse lyric lookup) not exposed through `fetchLyrics`.** The provider adapter supports `lyricsSearch` (YTM capability), and the search backend uses it, but the lyrics pane has no "find tracks by lyric line" entry point through the playback API.

## Downloads

| Layer | Route | Status |
| --- | --- | --- |
| Flutter Blood host | `DownloadsFlow` → `MusicLibrary.offlinePage`/`manageDownload` → `_BloodPlaybackApi.offlinePage`/`manageDownload` ([blood_playback_api.dart:636-669](../../../vehicoule/apps/flutter/lib/blood/blood_playback_api.dart:636)) | **Stubs.** `offlinePage` returns `OfflinePage(items: [])`; `manageDownload` returns `PlaybackProblem.unavailable`. Revision fencing works (stale revision → `null`/`failed`). |
| Rust reference | `vehicoule-core/src/downloads.rs` `DownloadManager` — `offline_page()`, `manage_download()`, `DownloadParams`, SHA-256 verification, resumable chunked transfers over `vehicoule-egress` | Working. Full implementation with `OfflineAction` (Cancel/Retry/Remove), `OfflineEntry`, `OfflineActionOutcome`. Exposed via `vehicoule-ffi` (`FfiDownloadParams`, `FfiOfflineEntry`, `FfiOfflineAction`). |
| Blood core | `Download` pure state machine ([core/downloads.blood](../../core/downloads.blood)) — phases `Idle/Active/Paused/Verifying/Published/Cancelled/Failed/Revoked`, attempt fencing, `Source.Download` only after verified publication | Working. No I/O; host feeds events. |
| Blood app | Cross-domain offline journey tests ([app/offline_journey_tests.blood](../../app/offline_journey_tests.blood)) — verified download plays, falls back to stream on file loss, stale callbacks ignored | Working. Tests only; no wire/API v1 exposure. |
| Blood bridge / API v1 | `BridgeClient` ([blood_client.dart](../../../vehicoule/apps/flutter/lib/blood/blood_client.dart)) | **No download ops.** The 28-op API v1 has no `download.*` or `offline.*` commands. |

### Findings (prioritized)

1. **P0 — Downloads are not wired through the Blood bridge to Flutter at all.** The Flutter Blood host's `offlinePage` and `manageDownload` are stubs. The Rust `DownloadManager` and the Blood core `Download` state machine both exist and are tested, but neither is reachable from the Flutter product UI when running on the Blood host. The Downloads page always shows empty lists and every action returns `unavailable`.

2. **P0 — No API v1 operations for downloads.** `BridgeClient` exposes 28 operations (queue, playback, library, playlists, bookmarks, settings) but zero download/offline commands. Adding `download.start`, `download.list`, `download.cancel`, `download.retry`, `download.remove` to the wire protocol is the prerequisite for any Flutter-side download UI on the Blood host.

3. **P1 — No host-side download event pump.** Even if API v1 ops existed, the Blood core `Download` state machine is pure — a host adapter must feed it `Progress`/`Complete`/`Verified`/`Failed`/`Revoked` events from real I/O. The Rust `DownloadManager` does this over `vehicoule-egress`; no equivalent adapter exists on the Blood side.

4. **P1 — No verified-copy publication path into the Blood catalog.** The Blood core requires `Download.update` with a `Verified` event to link `Source.Download` into the `Catalog` ([core/downloads.blood](../../core/downloads.blood)). The Flutter host's `_catalog` is an in-memory `Map<String, BloodTrackMeta>` with no concept of download sources. Playback of downloaded copies cannot work until the catalog resolves `Source.Download`.

5. **P2 — `OfflineEntry` / `OfflinePage` Pigeon models exist but are unused by the Blood host.** The generated types ([playback.g.dart:1557](../../../vehicoule/apps/flutter/lib/playback.g.dart:1557)) and the `DownloadsFlow` UI ([downloads_flow.dart](../../../vehicoule/apps/flutter/lib/downloads/downloads_flow.dart)) are fully built and tested against Pigeon mock channels ([downloads_bridge_test.dart](../../../vehicoule/apps/flutter/test/downloads_bridge_test.dart)), but the Blood host never populates them.

6. **P3 — `Track.downloadId` origin stamping has no Blood-host counterpart.** `DownloadsFlow._trackForEntry` stamps `downloadId` as the exclusive playback origin for verified music copies. The Blood host's `_buildTrack` accepts a `downloadId` parameter but nothing ever sets it, since no download entries exist.

## Summary

| Gap | Priority | Blocking |
| --- | --- | --- |
| Downloads: no API v1 ops, no host adapter, stub UI endpoints | P0 | Entire Downloads feature on Blood host |
| Lyrics: Flutter bypasses Blood core pipeline (no coordinator, no parse_lrc, no load fencing) | P1 | Parity with Blood core guarantees |
| Lyrics: no word-level sync in Flutter UI | P2 | Feature parity |
| Downloads: no verified-copy catalog integration | P1 | Offline playback on Blood host |
