# Downloads audit: offline copies, quotas, resumption, integrity, eviction, rights

Scope: offline downloads across the three pinned checkouts (see [inventory](../inventory.md)). Read-only source and test inspection; nothing was executed. Paths are repo-relative, prefixed by checkout: `vehicoule/` (Rust + Flutter, fdbb082), `vehicoule-plugins/` (5e7bdd4), `vehicoule-blood/` (working tree). Evidence class per claim: **observed** (code + tests), **gap** (verified absence), **risk** (inspection only).

## Observed behavior matrix

| Area | Rust reference `vehicoule/` | Flutter `vehicoule/apps/flutter/` | Blood `vehicoule-blood/` | Contract `vehicoule-plugins/` |
| --- | --- | --- | --- | --- |
| Transfer pipeline | `crates/vehicoule-core/src/downloads.rs:1757` `DownloadManager::run_download`: `.part` file, bounded writer channel (cap 8), `sync_all`, atomic rename | `pigeons/playback.dart:829` `startTrackDownload` etc.; `lib/downloads/downloads_flow.dart` pages of 40 (max 100), version-guarded actions | none: no transfer state in `core/`, `app/`, `storage/` | none: guests never move media bytes; host `http_request` only (`contract/CONTRACT.md` §2) |
| Resumption | resume only when prior record matches `source_url` + `etag` + `part_len < total_bytes`; HTTP 200 instead of 206 restarts at 0; identity mismatch deletes `.part` (`downloads.rs:1757` `run_download`, `:2967` `open_part_and_hash_prefix`) | host-driven | none | `Stream.expiresAt?`/`contentLength?` (`CONTRACT.md` §5); `vehicoule/crates/vehicoule-core/src/playback/resolver.rs:697` `pick_best_stream` filters expired URLs |
| Integrity | incremental SHA-256 + size check vs `total_bytes`; digest persisted before rename; `downloads.rs:506` `recover_interrupted_finalizations` re-verifies after crash; corrupted finals removed, error `corrupted_final_file` | displays status only | none | n/a |
| Cancellation | `CallCancel`; `downloads.rs:544` `cancel`, `:567` `cancel_downloads_for_media`, `:588` `cancel_all`; cancel/revoked delete `.part`, status `Cancelled` | `DownloadsFlow` monotonic feedback tokens | none | host aborts guest call on deadline (`CONTRACT.md` §2) |
| Quotas / eviction | **gap**: no download quota or eviction anywhere; only unrelated bounded maps: `vehicoule/crates/vehicoule-ffi/src/bridge.rs:24` `MAX_REGISTERED_STREAMS = 32` LRU, plugin trust eviction `vehicoule/crates/vehicoule-plugins-host/src/runtime.rs:356` `evict_unauthorized_slots` | artwork LRU only: `lib/artwork/artwork_store.dart:40` (96 entries / 32 MiB) | none | per-call request/response size caps only (`CONTRACT.md` §2) |
| Rights changes | `GrantToken::is_revoked` checked at open, write loop, commit (`vehicoule/crates/vehicoule-egress/src/client.rs:44`); mid-transfer revocation → `Cancelled`/`revoked` + `.part` deleted; verified completed copies stay listed and playable with zero providers; resolver re-resolves and drops revoked grants (`resolver.rs:152` `invalidate_revoked_plugin`, `:210` `resolve_authorized_local_path` roots check); plugin revocation evicts slots and invalidates playback (`vehicoule/crates/vehicoule-desktop/src/lib.rs:237`) | revision guards in `DownloadsFlow` | `core/catalog.blood:49` `Catalog.resolve` prefers `.Download(_)` unconditionally; host verification required by `docs/ARCHITECTURE.md:23` but not implemented | catalog revocation/delisting → host evicts guest instance |
| Offline listing | `downloads.rs:620` `offline_page`: bounded 1..=100, deterministic order, strict transfers/copies partition; copies require a verified non-empty regular file directly in `downloads_dir` (no `.part`, symlinks, imports); (dev,ino) alias protection; `reclaimable_bytes` (`:1285`); scale test `vehicoule/crates/vehicoule-core/tests/offline_page_scale.rs` | two lists (transfers / copies) in `DownloadsFlow` | `app/availability.blood:12` `availability` maps source kind only | n/a |
| Management actions | `downloads.rs:877` `manage_download`: version-checked `Cancel`/`Retry`/`Remove` → `Rejected` on stale version; Remove preserves library state | version + revision guards | none | n/a |

Reference tests (observed, not run here): resume+revocation `downloads.rs:3366`, 200-instead-of-206 `:3755`, unvalidated partial replaced `:3336`, cancel mid-stream `:3694`, crash-after-rename recovery `:4011`, symlink/traversal refusal `:4320`, stale-confirmation rejection `:5619`, remove preserves library `:5941`, blocked-scan vs cancel/commit races `:6745`, `:7101`, `:7263`.

## Verified gaps

1. **Blood has no download subsystem**: no records, transfers, integrity, resumption, cancellation, or offline listing — only the opaque `Source.Download { id }` key (`core/catalog.blood:11`) and its unconditional preference in `Catalog.resolve` (`core/catalog.blood:55`).
2. **No quota or eviction policy for downloaded bytes in any layer** (grep-verified across all three checkouts). `reclaimable_bytes` exists only as a Rust UI metric.
3. **Reference pipeline is music-only**: `downloads.rs:3106` `pick_download_stream` keeps progressive `audio/` streams; `downloads.rs:2379` sets `playable` only for music tracks. Video/books copies are listed but never playable offline — a legacy defect; M5 requires offline copies and resume for each medium.
4. **Error taxonomy exists only in Rust**: `cancelled`, `revoked`, `identity_mismatch`, `range_not_satisfiable` (416), `egress_error`, `io_error`, `no_stream`, `provider_error`, `resolve_failed`, `corrupted_final_file` (`downloads.rs:2152-2278` `record_*_failure_async` mappers). Blood defines none.

## Suspected risks (inspection only)

- **R1**: `Catalog.resolve` returning `.Download(_)` without existence/integrity check can serve a deleted or corrupted file if the host does not re-verify before playback (`core/catalog.blood:55`; flagged in `docs/MIGRATION.md`).
- **R2**: unbounded disk growth — no layer accounts total downloaded bytes; no eviction means orphaned `.part` files rely solely on `remove_pending_download_files` (`downloads.rs:1478`) at startup in the reference.
- **R3**: stream URL expiry (`expiresAt`, default TTL 15 min `resolver.rs:22`) during long transfers surfaces as a generic egress error; the reference re-resolves only on explicit Retry (`downloads.rs:1217` `retry_access_for_record`).

## Desired corrections (owning layer)

- **C1 (core)**: download record model mirroring `vehicoule/crates/vehicoule-core/src/model.rs:298` `DownloadRecord` (status, bytes, etag/last_modified, sha256, error_code); keep device-local keys opaque as `Source` does.
- **C2 (host adapter)**: transfer pipeline with `.part` + Range resume, verify-before-rename, crash recovery, egress policy per `CONTRACT.md` §2. **Retain the Wasm guest format**: downloads stay host-owned; the contract has no download method and adding one would be a major wire change (`CONTRACT.md` §1).
- **C3 (app)**: re-verify download handles before playback, unlink revoked handles, fall back to a remaining source without deleting the saved item (`docs/ARCHITECTURE.md:23,31`).
- **C4 (product decision, app + host)**: define a quota/eviction policy before M5. None exists today; VISION requires only that cached bytes stay local — do not invent limits.
- **C5 (core + app)**: extend offline copies to video and books per M5; do not copy the music-only `playable` restriction.

## Deterministic acceptance scenarios

1. Resume authorized: seeded `.part` + record with matching etag, server answers 206 → completes, SHA-256 matches, status `Completed`.
2. Resume refused: etag changed or server answers 200 → restart from 0; identity mismatch → `Failed`/`identity_mismatch`, `.part` deleted.
3. Cancel mid-stream → `Cancelled`/`cancelled`, `.part` removed, saved item intact.
4. Grant revoked mid-stream → `Cancelled`/`revoked`, `.part` removed; other completed copies unaffected.
5. Crash between rename and `Completed` commit → reopen recovers by re-verification; truncated final → removed, `Failed`/`corrupted_final_file`.
6. Stale-version `Cancel`/`Remove`/`Retry` → `Rejected`, no state change.
7. Remove completed copy → file deleted; library item, likes, playlists, history preserved.
8. `offline_page` limit 0 or 101 → `InvalidInput`; deterministic order across pages; symlink/`.part`/import files never listed as copies.
9. Provider disabled + local file lost → item stays visible, availability `Unavailable`, nothing deleted.
10. Quota (once C4 is decided): exceeding the budget → a defined error, never silent eviction.
