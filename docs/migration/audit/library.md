# Audit: saved library, favorites, playlist edit semantics

> Baseline 7f1ceca. D30 now defines unsave and the application implements it.

Scope: saved items, favorites, playlist create/rename/append/move/remove/delete, duplicates, batch atomicity, deletion. Sources read (not executed): this checkout (`core/library.blood`, `core/library_snapshot.blood`, `core/library_tests.blood`, `core/playlist_tests.blood`, `core/playlist_order_tests.blood`, `core/library_snapshot_tests.blood`, `app/application.blood`, `app/playlists.blood`, `app/save_tests.blood`, `app/playlists_tests.blood`, `storage/checkpoint.blood`); reference `../vehicoule` at `fdbb0820` (`crates/vehicoule-core/src/db.rs`, `apps/flutter/lib/music/playlist_editor.dart`, `playlist_flow.dart`, `music_library.dart`); `../vehicoule-plugins` at `5e7bdd4` (`contract/schemas/catalog.schema.json`). Paths below are relative to each checkout root; `db.rs` means `../vehicoule/crates/vehicoule-core/src/db.rs`.

## Observed behavior matrix

| Concern | Blood (this repo) | Rust reference | Dart client |
| --- | --- | --- | --- |
| Saved items | `Set<Item>`; `Library.save` idempotent, returns insert result (`core/library.blood:61`) | library = `media_items` row; `delete_media_item` (`db.rs:795`) | no delete call site found |
| Unsave / remove saved | **no operation exists** (core, app, storage) | `delete_media_item` cascades to `collection_items`, `liked`, progress; stages download removal in same tx (`db.rs:795-812`) | none found |
| Favorites | independent `Set<Item>`; `set_favorite` accepts any `Item`, saved or not (`core/library.blood:65`; tested `app/save_tests.blood:25`) | `liked` flag on `media_items`; `set_liked_conn` no-op `false` on missing id (`db.rs:3997`); `toggle_liked` atomic, `Ok(None)` if absent (`db.rs:1608`) | via bridge |
| Entry identity | `PlaylistEntry{serial}` occurrence IDs, library-lifetime high-water mark (`core/library.blood:10,72-78,137`; D17) | position is identity: PK `(collection_id, position)`, no occurrence id (`db.rs:85-92`) | version + position captured when menu opens (`playlist_editor.dart:516-517`) |
| Duplicates in playlists | allowed; each occurrence independently removable/movable (`core/library_tests.blood`) | allowed (no UNIQUE on `media_id`); remove/move by position | moveUp/moveDown/remove by position |
| Batch append | `append_many` all-or-nothing on validation (empty, missing playlist, serial exhaustion); order and duplicates preserved (`core/library.blood:80`; `core/playlist_tests.blood`) | no batch API; one `Append` per edit in `BEGIN IMMEDIATE` (`db.rs:2393`) | one edit per call |
| Single append destination | `Library.append` auto-creates a missing playlist via `push_entry` (`core/library.blood:72`; tested as "legacy" `core/playlist_tests.blood:24`) | `Append` requires existing playlist + CAS, else stale (`db.rs:2433`) | n/a |
| Move | `move_entry(entry, before: Option)`; resolves both identities first; no-op/missing → `false`, order unchanged (`core/library.blood:107,114`; property test `core/playlist_order_tests.blood`) | position `from`/`to`; rotates `media_id`+`added_at_ms` across span, positions fixed; `from==to` → `mutated:false`; out of range → `InvalidInput` (`db.rs:2553-2648`; tested `db.rs:8601,9486`) | by position |
| Concurrency control | none in core (single-writer value model); host serializes actions | `cas_version` + triggers bump on any collection/item change incl. cascades (`db.rs:622-658,4640`); stale → `{stale:true}`, not an error; exactly one of two racing edits wins (tested `db.rs:9342`) | treats `stale` as not-committed (`music_library.dart:190-203`) |
| Create/rename validation | trim; blank, duplicate id, unchanged name → `false` (`core/library.blood:28-44`) | trim; blank → `InvalidInput`; create mints UUID; rename requires CAS (`db.rs:4614,2393`) | surfaces `problem` |
| Delete playlist | `delete_playlist` → `bool`; entry serials never reused; saved, favorites, active playback untouched (`core/library.blood:46`; tested `core/playlist_tests.blood:60`, `app/playlists_tests.blood:33-36`) | CAS-checked `Delete`; FK cascade removes `collection_items`; `media_items` untouched (`db.rs:2651`) | via bridge |
| Error surface | core returns `bool`/`Option`; app maps every failure to `Change.None` (`app/application.blood:18-45`, `app/playlists.blood`) — failure indistinguishable from no-op | `Result<_, CoreError>` with `InvalidInput`/`NotFound` plus `stale` flag (`db.rs:362-367`) | `PlaylistResult{stale, problem}` |
| Persistence | JSON snapshot v1, `deny_unknown_fields`, rejects duplicate ids/serials, serial 0 or above high-water, unknown kinds (`core/library_snapshot.blood:90`; tests `core/library_snapshot_tests.blood`); `storage.save` writes library+sessions in one `transaction_immediate` and decodes existing data before replacing (`storage/checkpoint.blood:39-58`) | SQLite schema v6+ with CAS triggers and migration tests (`db.rs:8513`) | n/a |
| Wasm guests | library state is host-side; contract `catalogPlaylist` is a read-only provider catalog fetch (`../vehicoule-plugins/contract/schemas/catalog.schema.json` `playlistInput`/`playlistOutput`) | gateway hosts guests | n/a |

## Verified gaps

1. **No unsave.** No Blood API removes a saved item; the reference exposes `delete_media_item` (`db.rs:795`). Whether user-initiated removal is in scope is a product decision (VISION requires entries to survive source loss, not to be undeletable); the operation itself is absent, not defective.
2. **Errors collapsed at the app boundary.** Every mutator returns `Change`, and all failures become `Change.None` (`app/application.blood:27-45`, `app/playlists.blood:10-32`). Missing playlist, blank name, serial exhaustion and no-op are indistinguishable. ROADMAP M2 requires testing concurrent edits and stale events; M3 requires compatibility fixtures for "commands, results, errors and events" — neither is expressible today.
3. **Inconsistent destination validation.** `Library.append` silently creates an unnamed playlist (`core/library.blood:72`) while `append_many` rejects a missing one (`core/library.blood:80-82`). The app exposes only `append_many`/`append_album` (`app/playlists.blood:24-32`), so the auto-create path is core-only today; any future single-append caller inherits it.
4. **No staleness detection for borrowed views.** Core has no version/CAS concept; safety today comes from the host re-borrowing rows after each action (`docs/ARCHITECTURE.md:17`). The reference detects stale writers via `cas_version` triggers, including cascade-invalidated CAS (tested `db.rs:8819,9342`).

## Suspected risks (not yet observed failing)

- **M3/M4 multi-writer storage or bridge.** When the storage adapter or Flutter bridge allows interleaved actions, occurrence serials alone cannot tell a view its borrowed rows are stale; a CAS-equivalent or generation counter will be needed at the app/host layer.
- **Serial exhaustion UX.** `append`/`append_many` fail at `u64` high-water (`core/library.blood:73,81`; tested `core/library_snapshot_tests.blood:200-226`); the failure is currently silent (`Change.None`), so exhaustion would look like a no-op.

## Intentional differences to preserve

- Favorites independent of saved items, settable on unsaved IDs (VISION "save without downloading"; tested `app/save_tests.blood:25`, `core/library_snapshot_tests.blood:108-126`). The reference couples `liked` to row existence; do not copy that coupling.
- Occurrence serials instead of position identity (D17; `docs/ARCHITECTURE.md:17`). Do not reintroduce position-keyed edits.

## Legacy defects not to copy

- Position-based remove/move (`db.rs:2493,2553`): a shifted list retargets the wrong duplicate; the Dart client mitigates only by capturing version at menu open (`playlist_editor.dart:516-517`).
- The reference's generic collection path (`add_to_collection`/`remove_from_collection`/`rename_collection`/`delete_collection`, `db.rs:2669-2760`) has **no CAS check**, unlike `edit_music_playlist`; `remove_from_collection` also renumbers positions (`compact_collection_positions`, `db.rs:2780`). Blood's single consistent path is correct; keep it.
- Reference move rotates `media_id` values across fixed positions and preserves `added_at_ms` per occurrence (tested `db.rs:8601`); Blood rows carry no added-at timestamp (`core/library.blood:13-16`). Observed difference; no requirement for it was found — record, do not invent one.

## Desired corrections (owning layer)

| # | Correction | Owner |
| --- | --- | --- |
| C1 | Typed failure surface at the app boundary distinguishing not-found / invalid-input / no-op / stale, so M2 stale-event tests and M3 error fixtures are expressible | `app` (`Change` or result type), backed by `core` result types |
| C2 | Make `Library.append` validate destination like `append_many` (reject missing playlist), or document the auto-create as the single intended path | `core/library.blood:72` |
| C3 | Decide and specify unsave semantics (remove from saved only vs reference-style cascade) before M3 persistence fixtures | product decision, then `core` + `app` |
| C4 | Define the multi-writer staleness story (generation or CAS) before the M4 bridge | `app`/host + `storage` adapter |

## Acceptance scenarios (deterministic, including errors)

Core (`./dev test core`):
1. Append the same recording 3x; remove the middle `PlaylistEntry`; the other two keep their serials and order; removing with the stale serial returns `false` and changes nothing (extends `core/library_tests.blood`).
2. `append_many` on a missing playlist, on `[]`, and near serial exhaustion each return `false` and leave `encode()` byte-identical (extends `core/playlist_tests.blood`, `core/library_snapshot_tests.blood:200-226`).
3. `move_entry` with a missing entry, a missing `before` destination, or `before == entry` returns `false` with order unchanged; `before = .None` moves to end (extends `core/playlist_order_tests.blood`).
4. `Library.decode` rejects: duplicate playlist id, duplicate entry serial, serial 0, serial above high-water, unknown item kind, blank or untrimmed name, unknown JSON field, `version != 1` — each with `InvalidLibrarySnapshot` (extends `core/library_snapshot_tests.blood`).
5. After C2: `Library.append` on a missing playlist returns `false` and creates nothing.

App (`./dev test app`):
6. After C1: append to a missing playlist, blank rename, and a no-op rename produce three distinguishable results; `delete_playlist` on a missing playlist is distinguishable from a successful delete.
7. Delete a playlist while a load is active: active load, position and queue unchanged (extends `app/playlists_tests.blood:33-36`); saved items and favorites unchanged.

Storage (probe, no build here):
8. `storage.save` refuses to replace an unreadable or newer-version checkpoint and recovers the previous complete checkpoint after a terminated mid-transaction writer (scenario in `docs/MIGRATION.md` "Storage experiment for D20"; adapter `storage/checkpoint.blood:39-58`).

M3/M4 (after C1/C4):
9. Two writers acting on the same base state: exactly one commits, the loser receives the stale signal; re-read then retry succeeds.

## Wasm guest format

No change proposed. Library, favorites and playlist edits are host-side state (`docs/ARCHITECTURE.md:15-17`); the only playlist-related guest capability, `catalogPlaylist`, is a read-only provider catalog fetch, and its schema stays untouched.
