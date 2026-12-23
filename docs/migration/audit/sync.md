# Sync audit: portable data, cross-device sync, offline edit conflict rules

Baselines: `vehicoule` @ fdbb0820 (Rust/Dart reference), `vehicoule-plugins` @ 5e7bdd4 (contract), this repo (Blood). Method: source and test inspection only; nothing was executed. Path convention: `vehicoule/` and `vehicoule-plugins/` prefix the sibling checkouts; unprefixed paths are relative to this repository. Line numbers cite the pinned baselines.

## Observed behavior matrix

| Area | Rust reference | Blood (this repo) |
| --- | --- | --- |
| Item identity | `MediaId` UUIDv4, `ProviderRef{plugin_id, role, provider_item_id}` unique per source (`vehicoule/crates/vehicoule-core/src/model.rs:101,152`; `db.rs` SCHEMA_V1_SQL) | `Recording`/`Cut`/`Edition` u64 IDs, fixture-supplied (`core/identity.blood:3-19`); device-local `Source` keys (`core/catalog.blood:8`) |
| Playlist occurrence identity | Position-based: `collection_items` PK `(collection_id, position)`; edits by position (`vehicoule/crates/vehicoule-core/src/db.rs` SCHEMA_V1_SQL, `edit_music_playlist` db.rs:2393) | `PlaylistEntry{serial}` minted per library; remove/move by entry (`core/library.blood:8,72,93,107`) |
| Edit conflict rule (one device) | CAS token `cas_version`, bumped by triggers on any membership change; stale edit returns `PlaylistEditResult{stale:true}`, no partial write (`db.rs:360,2393,618-660,4640`) | Bool/`Change` returns, no revision token at the application boundary (`app/application.blood:18`; `app/playlists.blood:11-32`) |
| Progress model | One row per `media_id` (`playback_progress` PK, `db.rs:95`; `PlaybackProgress` `model.rs:244`) | Per-cut video map, per-edition passage, per-layout page (`core/sessions.blood:41`; `core/reading.blood:24-34`) — matches VISION.md and D12 |
| Progress conflict rule | Last-writer-wins guarded by `updated_at_ms` (`upsert_progress_conn`, `db.rs:4471-4481`) | No timestamps in `Sessions.encode` (`core/sessions.blood:304`); in-memory last write wins, nothing portable |
| Portable document | `BackupDocument` JSON; `export_backup_json`/`import_backup_json` (`db.rs:167,3315,3409`): 32 MiB cap (`db.rs:28`), schema v1, atomic, rejects provider-ref rebinding, rejects divergent existing collection membership (`import_collections` `db.rs:3896`), local-newer collection wins, history dedup | Full-state JSON snapshots `Library.encode/decode` (`core/library_snapshot.blood:58,90`) and `Sessions.encode/decode` (`core/sessions.blood:304,335`): version 1, `deny_unknown_fields`, rejects duplicate IDs/serials; replace-whole-state, no merge, no metadata (docs/ARCHITECTURE.md:53) |
| Checkpoint storage | Schema migrations v1 to v11 in `LibraryStore::init_connection` (`db.rs:31,457-670`) | Single-row SQLite, version 1 only; save re-validates then replaces in one immediate transaction (`storage/checkpoint.blood:18,30,39`); errors leave file byte-for-byte unchanged (probes/storage/README.md:18) |
| Offline copies | Device-local paths, strong-ETag resume; `manage_download` rejects stale `version` (`vehicoule/crates/vehicoule-core/src/downloads.rs:94`; docs/PLAN.md:90) | `Source.Download` device-local; resolve prefers download (`core/catalog.blood:8-12,50`) |
| Cross-device sync | Absent. No transport, account or merge code anywhere in the workspace | Absent. Goal only: D11, D22 under evaluation (docs/DECISIONS.md:16,42); docs/archive/PLAN.md:85; M1 scenario 4 runs "without a sync service" (docs/archive/PLAN.md:53) |
| Provider artifact format | Wasm guests, wire 1.1, single `vehicoule_invoke` export (`vehicoule-plugins/contract/CONTRACT.md` §2); stable `providerId` (§3) | D28 retains Wasm (docs/DECISIONS.md:43) |

Other observed differences: Rust enforces FK `collection_items.media_id -> media_items`; Blood does not check that playlist rows reference saved items (`core/library_snapshot.blood:90-137`) — consistent with in-memory `Library.append`, which also does not (`core/library.blood:72`). Queue `Entry` identities are session-scoped (D24, `core/sessions.blood:5`), so queue occurrences have no device-independent identity, unlike `PlaylistEntry` serials.

## Verified gaps

- G1: No merge semantics exist in either implementation. Rust import rejects any divergent existing collection atomically instead of merging (`db.rs:3896`); Blood decode replaces whole state. D22 conflict resolution has no data-model support: Blood snapshots carry no timestamps or per-entity revisions.
- G2: Blood ID allocation is undefined for portable data: u64 item IDs are fixture-supplied (`core/identity.blood:3`) and playlist IDs are caller-supplied (`core/library.blood:28`). Two devices minting IDs independently can collide; decode rejects duplicate playlist IDs only within one document (`core/library_snapshot.blood:90`).
- G3: No stale-edit token at the Blood application boundary (G3 vs Rust CAS): concurrent editors cannot be rejected deterministically.
- G4: Blood checkpoint has no migration path: version != 1 fails `Unsupported` (`storage/checkpoint.blood:18`); Rust migrates v1 to v11. D20 remains under evaluation.
- G5: Portable scope is undefined in Blood: the checkpoint excludes track metadata and artwork (docs/ARCHITECTURE.md:53), and core has no history or bookmarks module yet, though ROADMAP M2 lists both among required sync-rule coverage (docs/ROADMAP.md, M2 row).

## Suspected risks (inspection only, not executed)

- R1: A future merge of two independently edited Blood snapshots has no defined outcome for the same playlist edited on both sides (add/add, remove/remove, move vs remove of the same entry serial).
- R2: Syncing queue state across devices is ill-defined because queue `Entry` serials are session-scoped (D24); only library `PlaylistEntry` serials persist across restarts.
- R3: Rust's all-or-nothing divergent-collection rejection (`db.rs:3896`) would make restore fail wholesale on any local edit if reused as the sync merge policy.

## Legacy defects not to copy

- L1: Position-based playlist occurrence identity and edit-by-position (`db.rs` SCHEMA_V1_SQL, `edit_music_playlist`). Blood occurrence serials (D17) already supersede this; the portable format must keep occurrence serials, not positions.
- L2: One progress row per `media_id` (`db.rs:95`) cannot express per-cut video or per-edition book progress required by VISION.md/D12. Keep the Blood `Cut`/`Edition` model; do not flatten it in the portable document.
- L3: Copying Rust's import rejection wholesale (R3) would turn every local edit into a restore failure.

## Desired corrections, owning layer, acceptance scenarios (proposed; policy owned by D22/D20)

| ID | Correction | Owning layer | Deterministic acceptance scenario (including errors) |
| --- | --- | --- | --- |
| C1 | Add revision/timestamp metadata to library and session snapshots so merge and LWW rules are decidable | core (`core/library_snapshot.blood`, `core/sessions.blood`) | Round-trip preserves revisions; decode rejects absent/zero revision with `InvalidLibrarySnapshot`/`InvalidSession`; an older progress write never overwrites a newer one (extends `upsert_progress_conn` semantics, `db.rs:4471`) |
| C2 | Revision-token guard on playlist edits at the application boundary, mirroring `cas_version` | app (`app/playlists.blood`, `app/application.blood`) | Edit with a previous revision returns a typed stale result and leaves entries and order unchanged; edit with the current revision succeeds; removing an already-removed entry returns no change and touches no other occurrence (extends `core/playlist_order_tests.blood`) |
| C3 | ID allocation and collision policy for portable data (who mints `Recording`/`Cut`/`Edition`/`Playlist` IDs) | core (`core/identity.blood`, `core/library.blood`) | Two libraries that mint the same playlist ID fail merge with a typed error and no partial application; disjoint ID spaces merge cleanly; decode keeps rejecting duplicate IDs (`core/library_snapshot_tests.blood:139`) |
| C4 | Versioned checkpoint migration path | storage (`storage/checkpoint.blood`, D20) | A v1 file upgrades; a future version fails `Unsupported` and the file stays byte-for-byte unchanged (extends probes/storage/README.md:18); interrupted write recovers the previous complete checkpoint |
| C5 | Define portable document scope: saved items, favorites, playlists with occurrence serials, per-cut/per-edition progress cross devices; `Source` keys, downloads, grants, stream URLs, caches stay local (VISION.md; `core/catalog.blood:8`) | core + app (`app/availability.blood`) | Export contains no device-local source data; import on a second device leaves saved items visible with zero resolved sources and no local copy (M1 scenario 4, docs/archive/PLAN.md:53) |
| C6 | Keep the Wasm guest format untouched (D28); portable documents reference providers only by `plugin_id` + provider item ID, as `ProviderRef` does | plugins contract (`vehicoule-plugins/contract/CONTRACT.md`) | Contract conformance fixtures unchanged; a portable-document round-trip alters no manifest, signature or guest artifact |

History and bookmarks (ROADMAP M2) need a data model before C1/C5 can cover them; their absence in `core/` is recorded as G5, not as a defect to fix by copying the Rust `play_history` table shape without a decision.
