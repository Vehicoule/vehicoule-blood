# Storage audit: durability, transactions, migrations, recovery, metadata, scalability

Scope: Rust reference (`vehicoule` @ fdbb082), Blood baseline (`vehicoule-blood` @ 7f1ceca), plugin contract (`vehicoule-plugins` @ 5e7bdd4). Read-only inspection; no builds run. Paths are repo-relative.

## Observed behavior matrix

| Axis | Rust reference | Blood baseline |
| --- | --- | --- |
| Persistence engine | SQLite WAL + FTS5, `crates/vehicoule-core/src/db.rs` (`LibraryStore::init_connection`, line 456) | Single-row SQLite via `bsqlite`, `storage/checkpoint.blood` (`save`/`load`) |
| Durability mode | `journal_mode=WAL`, `synchronous=NORMAL` (db.rs:461-462) | `transaction_immediate` (checkpoint.blood:46); sync mode not set by adapter |
| Write transactions | `TransactionBehavior::Immediate` on all writes (e.g. `ingest_provider_item_with_extra`, `delete_media_item`, `import_backup_json`) | `db.transaction_immediate` wrapping delete+insert of the single state row |
| Read consistency | Deferred read tx for `export_backup_json` (db.rs:3315); `queue_items` read tx (db.rs:376) | Single-row read; no multi-statement read tx needed |
| Concurrency control | CAS via `cas_rev`/`cas_version` columns + triggers (db.rs:644-690); `PlaylistEdit.stale` flag | Optimistic via `PlaylistEntry` serials; stale removal returns `false` (`Library.remove_entry`) |
| Schema versioning | `PRAGMA user_version`, `SCHEMA_VERSION=11` (db.rs:19); incremental `if current_version < N` blocks (db.rs:471-697) | Version column in state row; `decode` rejects `!= 1` as `Unsupported` (checkpoint.blood:20) |
| Future-version rejection | `CoreError::Storage` when `user_version > SCHEMA_VERSION` (db.rs:466-470) | `bsqlite.Error.Unsupported` (checkpoint.blood:20) |
| Corrupt-file detection | None: no `PRAGMA integrity_check`/`quick_check` anywhere in `crates/` | `decode` fails `Corrupt` on bad row count, missing cells, bad JSON (checkpoint.blood:13-28) |
| Corrupt-row handling | Export fails rather than emitting bad backup; row left for repair (test `legacy_kind_mismatch_cannot_produce_an_unrestorable_backup`, db.rs:5070) | `save` refuses to overwrite an unreadable checkpoint (checkpoint.blood:44-45) |
| Download crash recovery | `recover_interrupted_finalizations` (downloads.rs:506): verifies sha256, removes corrupt/symlinked finals, marks `Failed` | No download subsystem yet |
| Backup/restore | `BackupDocument` v1 (db.rs:167); `export_backup_json`/`import_backup_json` (db.rs:3315,3409); 32 MiB cap; idempotent; excludes downloads, settings, plugins, local folders, playback session | No export/import; checkpoint is the only persistence format |
| Metadata persistence | `app_settings` table with key/value byte caps (db.rs:22-23); `upsert_media_item_conn` preserves likes and richer fields on conflict | `Metadata` (core/metadata.blood) is in-memory only; not part of `Library.encode` or checkpoint |
| Scale evidence | `tests/offline_page_scale.rs` (5,000+ files, batched alias checks); partial indexes; `MAX_LAZY_DOWNLOAD_ATTEMPTS=4` (snapshots.rs:27) | `core/perf_tests.blood` `bench_playlist_10k`: 10,000 entries, zero-alloc read path |
| Connection model | Single `Arc<Mutex<Connection>>` — all reads and writes serialized (db.rs:252-254) | Single connection per `load`/`save` call; no pooling |

## Verified gaps

1. **Rust `synchronous=NORMAL`** (db.rs:462): with WAL, committed transactions can be lost on OS crash or power failure. Acceptable for a library app only if explicitly decided; currently undocumented.
2. **No integrity check on open** in either implementation. A corrupted SQLite file surfaces only as a query error, with no diagnostic path to distinguish corruption from other I/O failures.
3. **Blood checkpoint is full-rewrite**: every `save` serializes the entire library and sessions as JSON into one row (checkpoint.blood:38-54). O(n) per save; no incremental persistence.
4. **Blood `Metadata` is not persisted** (core/metadata.blood vs storage/checkpoint.blood). After restart, all display metadata (titles, artists, artwork refs) is lost while library identity survives.
5. **Blood has no migration path**: only version 1 exists; anything else is `Unsupported`. No upgrade story from a future v2.
6. **Rust backup is partial**: `BackupDocument` (db.rs:167-176) omits downloads, app settings, installed plugins, local folders, and the playback session row.
7. **Single mutex serializes all DB access** in Rust (db.rs:252). Read concurrency is zero; a long write blocks all reads.

## Suspected risks (not exhaustively verified)

- WAL auto-checkpoint tuning absent; `-wal` file may grow unbounded under write-heavy load.
- FTS5 index rebuild path (`INSERT INTO media_items_fts(media_items_fts) VALUES('rebuild')`) not found; index drift recovery unclear.
- `randomblob(16)` in CAS triggers (db.rs:668-690) makes `cas_version` non-deterministic across backup/restore cycles.

## Desired corrections

| # | Correction | Owning layer | Acceptance scenario (deterministic, incl. errors) |
| --- | --- | --- | --- |
| 1 | Document or change `synchronous` mode; if `NORMAL` is kept, record the power-loss tradeoff in `docs/DECISIONS.md` | Rust core (`db.rs::init_connection`) | Open DB, commit a like, `kill -9` the process (not OS). Row persists. Then simulate OS crash via `PRAGMA synchronous=FULL` comparison test; document which transactions survive. |
| 2 | Run `PRAGMA quick_check` on `LibraryStore::open`; surface `CoreError::Storage` with a distinct message on failure | Rust core (`db.rs::open`) | Corrupt a DB file (flip bytes in the middle). `open` returns `Storage` error mentioning integrity; file untouched. |
| 3 | Add incremental persistence or batching to the Blood checkpoint adapter; bound full-rewrite frequency | Blood storage (`storage/checkpoint.blood`) | Save 10,000-item library twice; second save with zero changes does not rewrite the row (mtime unchanged). |
| 4 | Include `Metadata` in the Blood checkpoint format under a new versioned field; bump checkpoint version with a migration from v1 | Blood core + storage (`core/metadata.blood`, `storage/checkpoint.blood`) | Save library + metadata, restart, restore: `Metadata.track(recording)` returns the saved `TrackInfo`. Load a v1 checkpoint: migrates forward, metadata empty, no data loss. |
| 5 | Define a v1→v2 migration path for the Blood checkpoint before any format change ships | Blood storage (`storage/checkpoint.blood::decode`) | Hand-craft a v1 checkpoint, open with v2 code: succeeds via migration. Hand-craft a v99 checkpoint: `Unsupported`, file unchanged. |
| 6 | Extend `BackupDocument` to cover downloads, settings, and local folders, or document the exclusion as intentional | Rust core (`db.rs::BackupDocument`) | Export → import into fresh DB: download records and settings present. Import a v1 backup (without those fields): succeeds, missing sections default empty. |
| 7 | Evaluate read/write connection split or WAL read parallelism; at minimum document the serialization constraint | Rust core (`db.rs::LibraryStore`) | Spawn 4 reader threads during a long write; measure block time. Record result in `docs/DECISIONS.md` either way. |

## Non-goals

- The Wasm guest format (`vehicoule-plugins/contract/CONTRACT.md`, wire `1.1`) is unchanged. Plugin wire compatibility is out of scope for this audit.
- No arbitrary requirements: every correction above traces to an observed gap or a documented roadmap milestone (M3: durability, crash recovery, metadata persistence, bounded operations on 10,000 items).
