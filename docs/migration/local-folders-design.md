# Local folder imports design (M6)

Implementation design for "Track folder" on the Blood stack. Companion to [offline-sources.md](offline-sources.md)
and [provider-downloads-design.md](provider-downloads-design.md) (shared catalog-v2 and native-adapter patterns).
Design only: no code, network, device or playback was exercised. Paths are relative to this repository unless
absolute; Flutter host paths are relative to `../vehicoule/apps/flutter`.

## Pinned constraints (unchanged by this design)

- D31 (only verified complete copies link), D34 (single-use identities, fresh attempt serials), D49 (verification
  bound to fresh scope/file ID/item), D55 (host owns transfer mechanics), D59 (live registrations expire on
  restart), D61 (u64 as canonical decimal strings, 4096-byte command bound, [app/wire_command.blood:4](../app/wire_command.blood:4)).
- Local audio invariant (host-verified model, [offline-sources.md](offline-sources.md) addendum): picked files are
  copied into app-owned `offline-v1/files/<fileId>.bin` with host-computed SHA-256; playback only via
  `LocalAudioPort.playLocal(localFileId:)` through the strict native resolver (owned regular file, no symlink /
  traversal, no provider fallback); **no external path, URI or URL ever crosses to Dart** — replies carry metadata
  maps only ([local_audio_import.dart:10](../../../vehicoule/apps/flutter/lib/blood/local_audio_import.dart:10),
  [blood_host.dart:1521](../../../vehicoule/apps/flutter/lib/blood/blood_host.dart:1521)).
- Legacy folder Pigeon `AudioImportApi.pickFolder/rescanFolder/stopFolder`
  ([pigeons/playback.dart:457](../../../vehicoule/apps/flutter/pigeons/playback.dart:457)) attaches only in
  non-Blood mode; `localFolders`/`localTracks(folderId)` return empty pages in Blood mode
  ([blood_playback_api.dart:693-711](../../../vehicoule/apps/flutter/lib/blood/blood_playback_api.dart:693)).

## 1. Semantics: what "Track folder" means

**Legacy reference (Rust + Android `FolderImport.kt`, read-only):**

- A tracked folder is a durable row `{id, title, uri, count, revoked, failed}`
  ([db.rs:369](../../../vehicoule/crates/vehicoule-core/src/db.rs:369)). `track_folder(uri, title)` is idempotent on
  the URI — a repeat grant reuses the folder ID and clears `revoked`/`failed`
  ([db.rs:1066](../../../vehicoule/crates/vehicoule-core/src/db.rs:1066)).
- Scan policy: BFS recursion, bounds `maxDepth 32 / maxDirectories 4096 / maxEntries 50000 / maxFileBytes 512 MiB`
  ([FolderImport.kt:126](../../../vehicoule/apps/flutter/android/app/src/main/kotlin/org/vehicoule/flutter/FolderImport.kt:126));
  audio pre-filter by MIME `audio/*`/`application/ogg` plus a 23-extension allowlist
  ([FolderImport.kt:31,169](../../../vehicoule/apps/flutter/android/app/src/main/kotlin/org/vehicoule/flutter/FolderImport.kt:31));
  virtual documents and directories excluded; oversize files skipped without failing the scan.
- Per-file identity: SAF `documentId` + stamp `"<size>:<mtime>"` (empty stamp forces reimport);
  `touch_folder_document` skips reimport only when the stamp matches AND the existing private copy is complete on
  disk ([db.rs:1172](../../../vehicoule/crates/vehicoule-core/src/db.rs:1172)). Duplicate content collapses by
  digest inside `prepare_audio_import` ([vehicoule-ffi/src/lib.rs:1754](../../../vehicoule/crates/vehicoule-ffi/src/lib.rs:1754)).
- Scan fencing: `begin_folder_scan` mints a generation token fencing prior in-flight scans; `finish_folder_scan`
  prunes unseen associations **only when both `revoked` and `failed` are false**; stale finishes are no-ops
  ([db.rs:1141,1297](../../../vehicoule/crates/vehicoule-core/src/db.rs:1141)).
- Stop: `stop_folder` deletes the tracking row and cascades associations but **keeps imported media items, private
  copies, likes, history and playlists** ([db.rs:1130](../../../vehicoule/crates/vehicoule-core/src/db.rs:1130));
  Android releases the persisted read grant before deleting the row ([FolderImport.kt:500](../../../vehicoule/apps/flutter/android/app/src/main/kotlin/org/vehicoule/flutter/FolderImport.kt:500)).
  Orphaned copies resurface under individual imports (`local_tracks(None)`).
- Grants: Android SAF `ACTION_OPEN_DOCUMENT_TREE` + persistable read-only URI permission
  ([FolderImport.kt:120](../../../vehicoule/apps/flutter/android/app/src/main/kotlin/org/vehicoule/flutter/FolderImport.kt:120));
  grant loss maps to `revoked`, bounds/errors to `failed`.
- Cold restart: folder rows, grants (system-persisted) and copies all survive; scans do not.

**Differences on the Blood host-verified model (this design keeps them):**

- Copies are app-owned: every imported file is published under `offline-v1/files/<fileId>.bin` with SHA-256
  verified by `OfflineStore._verifyAndPublish`; the original can be moved or deleted without affecting playback.
  Legacy tracks reference external paths/URIs directly.
- Duplicate detection is **global by content digest** (SHA-256), not per-folder document ID + stamp: one digest →
  one `fileId` → one track, across folders and single picks.
- Folder identity is an opaque host-minted canonical u64 `folderId`; grant material (tree URI / bookmark) is stored
  **app-privately on the native side**, keyed by `folderId`, and never crosses to Dart. Repeat-pick dedup
  (same tree → same `folderId`) is resolved natively, mirroring legacy URI idempotency without leaking URIs.
- Grant revocation affects only **rescan**, never playback of already-published copies (they are app-owned).
- Stop keeps copies and tracks (legacy retention); membership is host-side metadata, not a Rust DB cascade.

## 2. Native folder adapters (macOS/Swift, Android/Kotlin)

New dedicated channels mirroring `org.vehicoule/blood_local_audio`:

- **Channels:** method `org.vehicoule/blood_local_folders`, event `org.vehicoule/blood_local_folder_events`. New
  files `android/.../BloodLocalFolders.kt` and `macos/Runner/BloodLocalFolders.swift`, registered in the Blood-mode
  branches of `MainActivity.kt` (alongside `attachBloodLocalAudio`,
  [MainActivity.kt:393](../../../vehicoule/apps/flutter/android/app/src/main/kotlin/org/vehicoule/flutter/MainActivity.kt:393))
  and `MainFlutterWindow.swift` (alongside the `blood_local_audio` handler,
  [MainFlutterWindow.swift:3620](../../../vehicoule/apps/flutter/macos/Runner/MainFlutterWindow.swift:3620)).
- **Grant storage (app-private, native-only):** Android keeps the persistable tree-URI grant (system-persisted) plus
  a `folderId → treeUri` map in native private storage under the support directory; macOS writes a security-scoped
  bookmark (`bookmarkData(options: .withSecurityScope)`) to `offline-v1/folders/<folderId>.bookmark`. No URI, path
  or bookmark byte appears in any reply or event map.
- **Methods** (args/reply maps; all u64s canonical decimal strings; Dart rejects any reply containing
  `uri`/`path`/`url`/`bookmark` keys):
  - `pickFolder {folderId}` → shows the picker (`NSOpenPanel.canChooseDirectories` with security-scoped access, or
    SAF `ACTION_OPEN_DOCUMENT_TREE` + `takePersistableUriPermission` read-only), stores the grant under `folderId`,
    inspects the root title. If the picked tree matches an existing stored grant, replies with the **existing**
    `folderId` (native-side dedup). Reply `{folderId, title, state: "granted"|"regranted"}`; null = cancelled.
    Errors: `invalid_args`, `revoked`, `failed`.
  - `scanFolder {folderId, scanId}` → loads the grant, validates it (lost grant → terminal `revoked` event), then
    enumerates off the main thread with legacy bounds (depth 32 / dirs 4096 / entries 50000) and a **256 MiB
    per-file cap unified with `bloodLocalAudioMaxPickBytes`** (the OfflineStore cap makes 512 MiB unpublishable
    anyway). Per audio file (legacy MIME/extension pre-filter, then full decode validation reusing
    `BloodLocalAudioImport` internals): bounded chunked copy into `offline-v1/incoming/<uuid>.part` with
    incremental SHA-256, then emits `fileStaged {folderId, scanId, fileName, title, artist, album, durationMs,
    size, sha256}` on the event channel. Files failing validation are skipped (counted), not scan-fatal. A new
    `scanFolder` on the same `folderId` preempts the prior scan; stale `scanId` events are dropped natively.
  - `cancelScan {folderId, scanId}` → aborts enumeration, deletes that scan's in-flight `.part` files, emits
    terminal `cancelled`. Idempotent.
  - `stopFolder {folderId}` → releases the persisted grant / deletes the bookmark, removes the native grant entry,
    replies `{folderId, state: "stopped"}`. Idempotent; never deletes published copies.
  - `listFolders {}` → cold-start reconciliation: checks every stored grant (Android `persistedUriPermissions`;
    macOS bookmark resolution + `startAccessingSecurityScopedResource`), replies rows `{folderId, grantValid}`;
    deletes orphaned grant entries with no Dart catalog row.
- **Events** on the event channel: `fileStaged` (above), `scanProgress {folderId, scanId, seen, imported, skipped,
  bytes}` throttled natively (≥ 500 ms or ≥ 1 MiB), and terminal `scanComplete {folderId, scanId, state:
  "completed"|"revoked"|"failed"|"cancelled", seen, imported, skipped}`. Every event carries `scanId` for fencing.
- **Publish path:** native only **stages**; the Dart host publishes each staged file through the existing
  `OfflineStore` verified-publish pipeline (section 4). One publish path, one digest trust root — the native
  download adapter's direct-publish pattern is deliberately not reused here.
- **Caps:** per-file 256 MiB; per-scan entries 50 000 / dirs 4 096 / depth 32; one active scan per folder
  (native lock, legacy `importLock`); total `offline-v1` quota 2 GiB (existing `_localAudioQuotaBytes`); folder
  catalog ≤ 500 rows (host side).
- **Unit-test seams:** Android — keep the legacy `DocumentTreeAccess` interface
  ([FolderImport.kt:237](../../../vehicoule/apps/flutter/android/app/src/main/kotlin/org/vehicoule/flutter/FolderImport.kt:237))
  as the injectable seam; pure JVM logic (bounds, `isAudioDocument`, scan fencing, grant-map keyed by opaque IDs)
  in a platform-free class tested without a device. macOS — inject `FolderPicker`, a grant-store protocol
  (temp-dir implementation in tests) and an enumerator protocol; Swift tests use temp directories + fake
  picker/resolver, mirroring the existing `RunnerTests.swift` import/resolve suites.

## 3. Blood API v1: expose `local_file.*` (recommended)

**Decision: expose `local_file.*` ops** wiring the existing `LocalFiles` registry
([app/local_files.blood:19](../app/local_files.blood:19)) so `Source.File` links exist in the Blood session catalog —
this closes the gap named in [offline-sources.md](offline-sources.md) ("`LocalFiles`/`Source.File` catalog linkage
is not exposed over API v1") and matches the downloads precedent (session-local registry + host-owned durable
catalog + restore on cold start). Folder **membership** stays host-side: `LocalFiles` has no folder concept, and
folders are a UI organizing notion, not a core source notion (legacy keeps them in separate tables too).

New `app/wire_local_files.blood` mirroring `app/wire_downloads.blood` (own strict decoder; hook in
`WireSession.dispatch` next to [app/wire_session.blood:100](../app/wire_session.blood:100) keeps core decode
byte-for-byte unchanged). Session-local fields on `WireSession`: `priv local_files: LocalFiles` (fresh scope per
session, D59) reusing the existing `device_catalog`, plus `priv local_file_revision: u64` fencing `local_file.list`
continuations. All ops non-mutating for the durable bridge (no checkpoint write, no schema change); all u64s
canonical decimal strings; ≤ 4096-byte commands; no paths/URLs/digests cross the wire (the host catalog keeps them).

| Op | Args | Reply value | Refusals |
| --- | --- | --- | --- |
| `local_file.begin` | `{file_id, item: {kind, id}}` | `{file_id, verification: {session, serial}}` | `verification_exhausted`, `invalid_item` |
| `local_file.verified` | `{file_id, verification: {session, serial}}` | `{file_id, linked: true}` — links `Source.File(file_id)` | `stale_verification`, `source_conflict` |
| `local_file.revoke` | `{file_id}` | `{file_id}` — unlinks `Source.File`, drops pending; idempotent noop | none |
| `local_file.remove` | `{file_id}` | `{file_id}` — core alias of revoke ([app/local_files.blood:50](../app/local_files.blood:50)) | none |
| `local_file.restore` | `{file_id, item: {kind, id}}` | `{file_id, linked: true}` — begin+verified in one op for cold-start re-registration of host-re-verified copies | `source_conflict` |
| `local_file.list` | `{start, limit, revision?}` | `{revision, total, has_more, rows: [{file_id, item}]}` — session link registry read for host reconciliation | `stale_revision` |

- `item` is track-only (`invalid_item` otherwise); the host mints `file_id` (canonical u64, existing
  `_nextLocalFileId` pattern, [blood_host.dart:1413](../../../vehicoule/apps/flutter/lib/blood/blood_host.dart:1413))
  and `track_id` (`deriveTrackId('local', file_id)`) and passes both.
- **New refusal codes** extend `ReplyRefusal` ([app/wire_reply.blood:4](../app/wire_reply.blood:4)):
  `StaleVerification` (`stale_verification`), `SourceConflict` (`source_conflict`), `VerificationExhausted`
  (`verification_exhausted`).
- **Events:** none in v1 — the host is the sole writer and learns outcomes from replies; it republishes its own
  snapshot (`_libraryRevision` bump). `local_file_revision` still increments on every applied mutation.
- **Integration:** on each verified publish the host calls `begin` → `verified`; on copy removal or tamper
  detection `revoke`; on cold start `restore` per published catalog row. Playback remains host-routed through
  `LocalAudioPort.playLocal` — the core link is availability metadata (D31/D55), not a playback dispatch change.

## 4. Flutter host & UI wiring

- **Scope injection:** new `LocalFolderImportScope` (InheritedWidget, pattern of `LocalAudioImportScope`
  ([local_audio_import.dart:184](../../../vehicoule/apps/flutter/lib/blood/local_audio_import.dart:184))) exposing
  `pickFolder()`, `rescanFolder(folderId)`, `stopFolder(folderId)` → `FolderResult`. `LocalFilesFlow._pickFolder`
  (:733), `_rescanFolder` (:839), `_confirmStopFolder` (:918) and `AudioImport._pickFolder`
  ([audio_import.dart:69](../../../vehicoule/apps/flutter/lib/music/audio_import.dart:69)) check
  `LocalFolderImportScope.maybeOf(context)` before falling back to the legacy Pigeon `AudioImportApi` — exactly the
  pickAudio pattern. Both scopes are installed by the Blood-mode wrapper in `main.dart`. Recommended: a new scope
  rather than extending `LocalAudioImportScope`, keeping the single-file scope stable.
- **Channel adapter:** new `lib/blood/local_folder_import.dart` — `BloodLocalFolderPicker`, a typed adapter over
  `org.vehicoule/blood_local_folders` + `_events` validating replies defensively like `LocalAudioPicker.pick`
  ([local_audio_import.dart:113](../../../vehicoule/apps/flutter/lib/blood/local_audio_import.dart:113)):
  canonical-u64 regexes, state enums, staged-file regular-file + size checks, and rejection of any map containing
  `uri`/`path`/`url`/`bookmark` keys. Owns the event subscription and pumps `fileStaged` into the host pipeline.
- **Durable catalogs (host-side):** extend `local_audio_catalog.json`
  ([blood_host.dart:1433](../../../vehicoule/apps/flutter/lib/blood/blood_host.dart:1433)) to schema v2 (v1 remains
  readable) with `origin: "local-import"|"folder-import"|"provider-download"`, `folderId?`, `sha256`, `size` —
  shared with the provider-downloads design §4 — plus a digest→fileId index rebuilt on load. New
  `local_folders_catalog.json` v1: rows `{folderId, title, revoked, failed, fileIds: [...]}`, atomic tmp+rename
  writes on a serialized chain, ≤ 500 rows. No paths/URIs in either file.
- **Paging:** `_BloodPlaybackApi.localFolders` ([blood_playback_api.dart:693](../../../vehicoule/apps/flutter/lib/blood/blood_playback_api.dart:693))
  pages the folder catalog → Pigeon `LocalFolder {id, title, count, revoked, failed}`
  ([pigeons/playback.dart:279](../../../vehicoule/apps/flutter/pigeons/playback.dart:279)), `count` = distinct
  published member fileIds, ordered case-insensitive title then id (legacy `idx_local_folders_title`).
  `localTracks(folderId)` pages membership → `_buildTrack(trackId, localOrigin: folderId)`;
  `localTracks(null)` pages individual imports + retained (orphaned) copies with `localOrigin: ''`. Revision
  fencing on `_libraryRevision` (existing pattern); deterministic ordering per the stable-list commit.
- **Import pipeline:** `fileStaged` → validate staged file → digest dedup (existing digest → reuse fileId, skip
  copy; new digest → mint fileId via `_nextLocalFileId`) → `OfflineStore.startTransfer` → `waitForTerminal` →
  catalog record (origin `folder-import`, `folderId`) → membership add → `local_file.begin`/`verified` →
  `_libraryRevision++` + `_publishPlayerSnapshot()`. Recommended: refactor `importLocalAudio`
  ([blood_host.dart:1306](../../../vehicoule/apps/flutter/lib/blood/blood_host.dart:1306)) into a shared
  `_publishStagedAudio(picked, origin, folderId?)` used by both single-pick and folder paths.
- **Rescan:** host mints a fresh canonical `scanId`, snapshots current membership, marks digests seen as
  `fileStaged` arrives; on `scanComplete(completed)` prunes membership entries not seen (legacy prune rule); on
  `revoked`/`failed` keeps membership untouched and sets the folder row flag (legacy: prune only when both false).
- **Stop/remove semantics (match legacy):** `stopFolder` releases the grant natively, removes the folder row +
  membership host-side, and **keeps published copies, tracks, favorites, history** — orphaned copies resurface
  under individual imports (`localOrigin: ''`). Per-copy deletion is a separate explicit per-track action (future;
  `local_file.revoke` + `OfflineStore.removeFile` + catalog row removal). Regrant: re-pick the same folder →
  native returns the existing `folderId` → host clears `revoked`/`failed` → rescan. Playback of published copies is
  unaffected by grant loss (app-owned files).
- **Cold-start reconcile:** after catalog load, call native `listFolders` → invalid grants become `revoked`; catalog
  rows with no native grant entry become `revoked`; re-verify each published file (exists + re-hash vs catalog
  SHA-256, download-adapter pattern) → tampered/missing rows are marked revoked, `local_file.revoke` pumped, hidden
  from listings; orphaned `incoming/*.part` from interrupted scans are deleted (folder scans do not resume
  mid-file); each surviving published row is re-registered via `local_file.restore`.
- **Localization:** reuse existing keys in `local_files_strings.dart` (`localTrackFolder`, `localWatchedFolders`,
  `localFolderAccessRevoked`, `localFolderStoppedNotice`, `localRescanFolder`, badges). Add at most two: a scan
  progress string and a stop-confirm body noting copies are kept.

## 5. Tests and milestones

**Tests** (all offline, synthetic only):

- Pure Blood: new `app/wire_local_files_tests.blood` (strict decode, 4096-byte bound, canonical u64, every refusal,
  stale-verification fencing, restore conflict, revision fencing, list paging); extend
  [app/offline_journey_tests.blood](../app/offline_journey_tests.blood) with a local-file journey (begin → verified
  → play → revoke → restart restore per D59).
- Dart SDK: new `probes/bridge/local_files_test.dart` scripted exchanges (pattern of `lyrics_project_test.dart`),
  fixtures in `probes/bridge/fixtures/v1.json` + `replay.sh` counts; update `docs/core/api-v1.md`.
- Flutter host: new `test/blood_local_folders_test.dart` (channel reply validation incl. URI/path-key rejection,
  event pump + scanId fencing, digest dedup across folders and single picks, folder catalog persistence,
  `localFolders`/`localTracks` paging + revision fencing, stop/revoke/regrant transitions, cold-start reconcile
  with fake channels), mirroring `blood_host_local_audio_test.dart`.
- Native: Android `BloodLocalFoldersTest.kt` (JVM-safe pure logic: bounds, `isAudioDocument`, scan fencing,
  grant-map with fake `DocumentTreeAccess`); macOS `RunnerTests.swift` additions (temp dirs, fake
  picker/grant-store/enumerator, staged copy + digest, bookmark round-trip, revoke detection, preemption).
- **Cannot verify without a device:** real SAF picker round-trip and persistable grant across reboot, real
  NSOpenPanel security-scoped bookmark behavior, audible playback of folder-imported copies, scan performance
  against slow/cloud document providers.

**Milestones (4 PR-sized):**

1. **Blood core + wire:** `app/wire_local_files.blood` (six ops), session fields (`local_files`,
   `local_file_revision`), refusal codes, tests, docs (`api-v1.md`, `DECISIONS.md` addendum). No Flutter/native.
2. **Dart SDK:** `BridgeClient` local-file methods, types, `wire.dart` validators, scripted tests, replay fixtures.
3. **Native adapters:** `BloodLocalFolders.kt` + `BloodLocalFolders.swift`, channel registration, unit suites on
   both platforms (split macOS/Android into two PRs if review size demands → 5 total).
4. **Flutter host + UI:** `local_folder_import.dart` (adapter + scope), catalog schema v2 + folders catalog,
   `importLocalAudio` refactor, `localFolders`/`localTracks` population, `LocalFilesFlow`/`AudioImport` scope
   wiring, `local_file.*` pump + cold-start reconcile, host tests.

**Open questions (recommended defaults in parentheses):**

1. Expose `local_file.*` vs host-only catalog (recommended: expose — section 3; clean fit with the existing
   `LocalFiles` machine and the downloads precedent).
2. Publish path for folder files (recommended: native stages, host publishes via `OfflineStore` — one publish path).
3. Per-file cap for folder scans (recommended: 256 MiB unified with single picks; legacy used 512 MiB).
4. Duplicate identity (recommended: global SHA-256 digest → one fileId/track; legacy used per-folder document ID +
   stamp plus path dedup).
5. Stop semantics (recommended: match legacy — keep copies/tracks/favorites; per-copy delete is a separate action).
6. Folder dedup on repeat pick (recommended: native-side tree match returning the existing opaque folderId).
7. Wire events for `local_file.*` (recommended: none in v1 — host is sole writer; replies + host snapshot suffice).
8. Retroactive wiring of existing single-file imports through `local_file.*` (recommended: yes, in milestone 4 —
   the shared publish path makes it nearly free and closes the offline-sources gap for all local audio).
