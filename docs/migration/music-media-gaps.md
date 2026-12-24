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

1. **P1 — Addressed: Flutter host now projects lyrics through Blood core when playing.** `fetchLyrics` still obtains provider text directly, but for the active matching load it sends bounded chunks through API v1 `lyrics.project` (`BridgeClient.projectLyrics`), applying the core `LyricsProjection` with load fencing and `Lyrics.parse_lrc` parsing; a rejected synced payload falls back to plain and stale-load refusals surface `unavailable`. When no active load matches the requested track, the bounded provider text is returned without projection. Word-level sync is still not rendered by Flutter.

2. **Source bounds.** Flutter independently validates plain and synced text
   before handing it to the player. It rejects blank variants, more than
   262,144 UTF-8 bytes or more than 4,096 lines. The other variant remains
   available. The active-load projection path now also enforces the core's bounds and parsing.

3. **P2 — No word-level sync surfaced to Flutter.** `ProviderLyricsResult.hasWordSync` is parsed but never used by `fetchLyrics`. The Blood core parses enhanced-LRC `<mm:ss.xx>` word tags into `LyricWord` entries; the Flutter `SyncedLyricsView` only renders line-level timing.

4. **P2 — No lyrics caching at the host level.** The Flutter `PlaybackShell` caches per-track in Dart, but the host itself has no cache. Every pane open re-calls the provider. The Blood core's `Application.lyrics` stores the timeline on the active load.

6. **P3 — `lyricsSearch` (reverse lyric lookup) not exposed through `fetchLyrics`.** The provider adapter supports `lyricsSearch` (YTM capability), and the search backend uses it, but the lyrics pane has no "find tracks by lyric line" entry point through the playback API.

## Downloads

| Layer | Route | Status |
| --- | --- | --- |
| Flutter Blood host | Provider downloads: `DownloadsFlow` → `MusicLibrary.offlinePage`/`manageDownload` → `_BloodPlaybackApi.offlinePage`/`manageDownload` still return empty pages/stubs. User-picked local audio: `LocalAudioPicker` → `BloodCoreHost.importLocalAudio` (OfflineStore SHA-256 verification and atomic publication) → durable local catalog → `localTracks` + `LocalAudioPort.playLocal`. | **Local files wired (synthetic tests); provider downloads remain blocked.** The pinned contract supplies no trusted length, digest or resume validator and URLs stay inside native hosts; see [offline-sources.md](offline-sources.md). |
| Rust reference | `vehicoule-core/src/downloads.rs` `DownloadManager` — `offline_page()`, `manage_download()`, `DownloadParams`, SHA-256 verification, resumable chunked transfers over `vehicoule-egress` | Working. Full implementation with `OfflineAction` (Cancel/Retry/Remove), `OfflineEntry`, `OfflineActionOutcome`. Exposed via `vehicoule-ffi` (`FfiDownloadParams`, `FfiOfflineEntry`, `FfiOfflineAction`). |
| Blood core | `Download` pure state machine ([core/downloads.blood](../../core/downloads.blood)) — phases `Idle/Active/Paused/Verifying/Published/Cancelled/Failed/Revoked`, attempt fencing, `Source.Download` only after verified publication | Working. No I/O; host feeds events. |
| Blood app | Cross-domain offline journey tests ([app/offline_journey_tests.blood](../../app/offline_journey_tests.blood)) — verified download plays, falls back to stream on file loss, stale callbacks ignored | Working. Tests only; no wire/API v1 exposure. |
| Blood bridge / API v1 | `BridgeClient` ([blood_client.dart](../../../vehicoule/apps/flutter/lib/blood/blood_client.dart)) | **No download ops.** API v1 has no `download.*` or `offline.*` commands; `lyrics.project` was added for load-scoped lyrics projection. |

### Findings (prioritized)

1. **P0 — Provider downloads are not wired through the Blood bridge, and the pinned contract blocks a lawful adapter.** The Flutter Blood host's `offlinePage` and `manageDownload` remain stubs for download jobs. The Rust `DownloadManager` and the Blood core `Download` state machine both exist and are tested, but provider content supplies neither a trusted length nor digest nor resumption validator, and stream URLs are deliberately confined to native audio hosts ([offline-sources.md](offline-sources.md)). User-picked local audio is now imported and played separately through `OfflineStore` and `LocalAudioPort`; it does not create download jobs.

2. **P0 — No API v1 operations for downloads.** `BridgeClient` exposes queue, playback, library, playlists, bookmarks, settings and `lyrics.project` but zero download/offline commands. Adding `download.start`, `download.list`, `download.cancel`, `download.retry`, `download.remove` to the wire protocol is the prerequisite for any Flutter-side download UI on the Blood host.

3. **P1 — No host-side download event pump.** Even if API v1 ops existed, the Blood core `Download` state machine is pure — a host adapter must feed it `Progress`/`Complete`/`Verified`/`Failed`/`Revoked` events from real I/O. The Rust `DownloadManager` does this over `vehicoule-egress`; no equivalent adapter exists on the Blood side.

4. **P1 — No verified-copy publication path into the Blood catalog.** The Blood core requires `Download.update` with a `Verified` event to link `Source.Download` into the `Catalog` ([core/downloads.blood](../../core/downloads.blood)). The Flutter host's `_catalog` is an in-memory `Map<String, BloodTrackMeta>` with no concept of download sources. Playback of downloaded copies cannot work until the catalog resolves `Source.Download`.

5. **P2 — `OfflineEntry` / `OfflinePage` Pigeon models exist but are unused by the Blood host.** The generated types ([playback.g.dart:1557](../../../vehicoule/apps/flutter/lib/playback.g.dart:1557)) and the `DownloadsFlow` UI ([downloads_flow.dart](../../../vehicoule/apps/flutter/lib/downloads/downloads_flow.dart)) are fully built and tested against Pigeon mock channels ([downloads_bridge_test.dart](../../../vehicoule/apps/flutter/test/downloads_bridge_test.dart)), but the Blood host never populates them.

6. **P3 — `Track.downloadId` origin stamping has no Blood-host counterpart.** `DownloadsFlow._trackForEntry` stamps `downloadId` as the exclusive playback origin for verified music copies. The Blood host's `_buildTrack` accepts a `downloadId` parameter but nothing ever sets it, since no download entries exist.

## Summary

| Gap | Priority | Blocking |
| --- | --- | --- |
| Provider downloads: pinned contract lacks trusted length/digest/resume and API v1 lacks download ops; UI endpoints remain stubs | P0 | Entire provider Downloads feature on Blood host; contract and host decision required |
| Local audio imports: folder imports still use legacy Pigeon `AudioImportApi`; device picker/audio untested | P1 | Local folder parity; physical device verification |
| Lyrics: Flutter projects active-load text through Blood core | Resolved (synthetic) | Word-level sync rendering remains open |
| Local verified copies: played through native `LocalAudioPort` using host catalog, not Blood core `LocalFiles` API v1 | P2 | Cross-host or Blood-core catalog integration |
