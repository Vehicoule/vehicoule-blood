# Audit: local discovery, permissions, scanning, relinking, source fallback

Read-only inspection of the pinned checkouts (see ../inventory.md); no builds, no network, no
devices. Paths prefixed `vehicoule/` or `vehicoule-plugins/` are sibling checkouts; unprefixed
paths are this repository. Evidence classes: **observed** (test-backed), **inspected** (code
reading), **suspected** (untested risk). The Wasm guest contract
(`vehicoule-plugins/contract/CONTRACT.md`) defines remote capabilities only (`search`,
`candidates`, `resolve-stream`, `catalog`); local files are host-side. No correction below
changes the guest wire format.

Primary symbols inspected: `resolve_authorized_local_path` / `resolve_item` / `merge_fallback_error`
(`vehicoule/crates/vehicoule-core/src/playback/resolver.rs:210,231,492`), load retry
(`vehicoule/crates/vehicoule-core/src/playback/coordinator.rs:1485`), folder lifecycle
(`vehicoule/crates/vehicoule-core/src/db.rs:1066-1460`), `ingest_file_tx` (`db.rs:4178`), SAF scan
and grants (`vehicoule/apps/flutter/android/app/src/main/kotlin/org/vehicoule/flutter/FolderImport.kt:151,260,427-786`),
Dart flow (`vehicoule/apps/flutter/lib/music/local_files_flow.dart:732-976`), FFI host roots and
imports (`vehicoule/crates/vehicoule-ffi/src/lib.rs:294,890-970,1677-1830`), desktop config and
ingest (`vehicoule/crates/vehicoule-desktop/src/lib.rs:42,445`), Blood source model
(`core/catalog.blood`, `app/availability.blood`).

## Observed behavior

| Area | Reference (vehicoule @fdbb082) | Blood baseline |
| --- | --- | --- |
| Discovery / import | Android: SAF pickers copy bytes into app-private `<downloads>/imports/<sha256>`; refs use pseudo plugin `local`, role `local_file` (`vehicoule/crates/vehicoule-ffi/src/lib.rs:915` `prepare_audio_import`, `:1677`; `vehicoule/crates/vehicoule-core/src/db.rs:4178` `ingest_file_tx`). Desktop: single-file `ingest_local_audio` stores the canonical path (`vehicoule/crates/vehicoule-desktop/src/lib.rs:445`); no watched-folder scan in `apps/desktop`. | `Source.File { id }` device-local key (`core/catalog.blood:8`); no import pipeline yet. |
| Permissions | Android: persistable SAF read grants on validated tree URIs; revocation flags the folder `revoked` and skips pruning (`vehicoule/apps/flutter/android/app/src/main/kotlin/org/vehicoule/flutter/FolderImport.kt:260,427,653`; `db.rs:1297` `finish_folder_scan`). Playback fail-closed via `allowed_local_roots` canonical-prefix check (`vehicoule/crates/vehicoule-core/src/playback/resolver.rs:210`; FFI roots = `[downloads_dir]` at `vehicoule/crates/vehicoule-ffi/src/lib.rs:294`; desktop config at `vehicoule/crates/vehicoule-desktop/src/lib.rs:42`). | Host resolves keys to revocable handles (`core/catalog.blood:6` comment); no root/grant model yet. |
| Scanning | Generation-fenced BFS with directory/entry/depth/byte bounds; stamp = size+mtime; unchanged stamp plus complete private copy skips reimport; unseen associations pruned only when `!revoked && !failed` (`FolderImport.kt:653` `scanLocked`; `db.rs:1141` `begin_folder_scan`, `:1172` `touch_folder_document`, `:1297`). Tests: `db.rs:9835,10383`; `vehicoule/crates/vehicoule-ffi/src/lib.rs:6656,6932`. | None; M2 scope (docs/ROADMAP.md). |
| Relinking | Re-picking the same tree URI reuses the folder id and clears `revoked`/`failed` (`db.rs:1066` `track_folder`); Android dedupe is content-addressed (private copy named by sha256, `db.rs:4178`). Desktop identity is the canonical path: moving a file orphans the old item. | `Catalog.link`/`unlink` with `SourceConflict` (`core/catalog.blood:28`); equivalence is caller-established. |
| Source fallback | Resolve order: authorized local (downloads size-checked, then local refs) → direct playback refs → candidate matching per plugin in sorted id order, merged error priority `MatchNeedsReview > Revoked > other > NoMatch` (`resolver.rs:231` `resolve_item`, `:483`); single remote retry on retryable error (`vehicoule/crates/vehicoule-core/src/playback/coordinator.rs:1485`). | `Catalog.resolve` prefers `Download`, skips disabled providers, else link order (`core/catalog.blood:50`); `app/availability.blood:12`. No re-resolve loop. |

Related scanning: interrupted-download recovery revalidates paths inside the downloads root and
refuses `imports` collisions and parent-directory escapes
(`vehicoule/crates/vehicoule-core/src/downloads.rs:2663` `validated_paths_in_dir`, `:2706`
`recover_interrupted_for_media_blocking`). Dart flow tests cover folder tracking, detail recovery,
stop confirmation and stale-read fencing (`vehicoule/apps/flutter/test/local_files_test.dart:72,256,702`).

## Findings, corrections and acceptance scenarios

| # | Class | Finding (evidence) | Correction · owning layer | Deterministic acceptance scenario |
| --- | --- | --- | --- | --- |
| G1 | Verified gap (inspected) | An out-of-roots local record aborts all fallback: `local_found = Some(Err)` breaks the download loop and `local_res?` returns before remote steps (`resolver.rs:270,292`); one rogue record also shadows later valid downloads and local refs. The existing test uses `EmptyGateway`, so lost remote fallback is untested (`vehicoule/crates/vehicoule-core/src/playback/tests.rs:1401`). | Skip unauthorized candidates during selection; keep fail-closed only at load · core source selection + host adapter | Item with (a) a download record outside roots and (b) an active provider ref resolves via the provider; the outside path is never handed to the player. Error case: no other source → authorization error surfaced, library entry unchanged. |
| G2 | Verified gap (inspected) | No playback-time fallback for local files: local loads clear `active_remote` (`coordinator.rs:1297-1298`) and the single retry requires `Some(remote)` (`:1491`), so a mid-playback read error surfaces without trying remaining sources. MIGRATION.md already requires "try a remaining source without deleting the saved item". | Re-resolve on source loss, preserving position · app (`app/application.blood`) + core | Local file deleted mid-playback → error event, then automatic re-resolve picks the remaining stream source at the reached position; saved item and local ref persist. Error case: no remaining source → `Unavailable`, entry visible (VISION.md). |
| G3 | Verified gap (inspected) | Downloads are size-checked at resolve (`len == downloaded_bytes` and `total_bytes`, `resolver.rs:250-266`) but `RefRole::LocalFile` refs get only canonicalize + is-file + roots (`:277-283`); a truncated or replaced file at a linked path plays unverified. | Host verifies availability before a `File` source is returned · host adapter + core contract | Truncate a linked local file → resolve skips it and falls back to the next source. Error case: all copies invalid → `Unavailable`, entry and refs unchanged. |
| G4 | Inspected difference | Relink asymmetry: Android dedupes by content digest (`db.rs:4178`), desktop by canonical path (`vehicoule/crates/vehicoule-desktop/src/lib.rs:445`); moving a file on desktop creates a new item while likes, playlists and history stay on the orphaned one. | Decide identity policy explicitly before storage lands · core (`core/identity.blood`) + docs/DECISIONS.md | Re-import the same bytes at a new path → same item identity, or a recorded deviation. Error case: two different byte streams at one path → distinct items, no silent overwrite. |
| R1 | Suspected risk (inspected, untested) | Known-size files over the 512 MiB bound are skipped without `touchFolderDocument` (`FolderImport.kt:745`, bound at `:130`), so a completed scan prunes their association (`db.rs:1297-1315`); a file that grows past the bound silently leaves the folder view (item survives as retained copy, `db.rs:1348`). | Define oversize policy (skip-but-keep vs fail scan) when scanning is implemented · host adapter + app | Rescan after a tracked file grows past the bound → association kept or scan fails; never a silent drop. Error case: bound exceeded mid-scan → `failed`, no pruning (matches current `!revoked && !failed` guard). |
| R2 | Suspected risk (inspected) | `stop_folder` (`db.rs:1132`) relies on `ON DELETE CASCADE` (schema `db.rs:549`) and does not release the SAF grant; release-or-fail lives only in the Android adapter (`FolderImport.kt:506-560`). Any new caller of FFI `stop_folder` (`vehicoule/crates/vehicoule-ffi/src/lib.rs:1723`) must replicate it or grants leak. | Keep grant release in the adapter contract; document the precondition · host adapter | Stop folder → persisted grant released before row deletion; release failure → folder kept, error surfaced. Error case: already-revoked grant → stop still completes. |
| R3 | Verified gap (observed) | Blood `Catalog.resolve` (`core/catalog.blood:50`) treats `File`/`Download` as usable without verification and has no error semantics; MIGRATION.md flags this ("Catalog trusts linked files and downloads"). M2 exit criteria (revoked access, retries, stale events, source fallback) are not yet implemented (docs/STATUS.md: M1 active). | Add host-verified availability and fallback orchestration per M2 · core + app | Disabled provider or revoked handle → resolve skips it, entry stays visible; stale event after re-resolve → ignored. Error case: all sources unusable → `Unavailable` with the merged priority error, never a deleted item. |

## Boundaries

- Do not copy G1's abort-all behavior; fail-closed belongs at load time only.
- The pseudo plugin id `local` is a host-internal ref namespace, not a Wasm guest; keep local
  discovery out of `CONTRACT.md` and retain the guest format unchanged.
- G4 must be resolved as an explicit decision, not inherited from either platform.
