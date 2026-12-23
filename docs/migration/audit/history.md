# History, privacy, progress retention and deletion audit

Scope: listening/watching/reading history, progress retention, privacy, deletion.
Sources: `vehicoule` @ fdbb0820 (Rust core, FFI, Flutter), `vehicoule-plugins` @ 5e7bdd4
(contract, guests), `vehicoule-blood` @ 6490219 (Blood core/app/storage). Paths are
repo-relative to each checkout. Read-only inspection; nothing was executed.

## Observed behavior

| Area | Behavior | Evidence |
| --- | --- | --- |
| Progress model | One row per item: position, duration, completed, updated_at | `vehicoule/crates/vehicoule-core/src/model.rs:244` `PlaybackProgress`; table `vehicoule/crates/vehicoule-core/src/db.rs:95` |
| History model | Append-only listen log: started_at, played_ms, completed | `model.rs:254` `PlayHistoryEntry`; table `db.rs:105` |
| Write ordering | Stale progress rejected (`WHERE excluded.updated_at_ms >=` stored) | `db.rs:4471` `upsert_progress_conn` |
| Atomic commit | Progress + history row in one immediate transaction | `db.rs:2926` `persist_playback` |
| History recording | Once per load, only if position > 0 or completed; on switch, stop, shutdown, natural end. Pause and backend error save progress only | `vehicoule/crates/vehicoule-core/src/playback/coordinator.rs:1637` `flush_current_progress`, call sites :682 :1214 :1246 :1467 vs :1204 :1500; test `vehicoule/crates/vehicoule-core/src/playback/tests.rs:909` |
| Periodic saves | Progress only, never history | `coordinator.rs:1608` `flush_periodic_progress` |
| Late loads | Unconfirmed/stale loads write no progress or history | `playback/tests.rs:1908` `stalled_switch_then_stop_attributes_progress_and_history_only_to_loaded_track`, :1986 |
| Cascade deletion | Deleting a media item deletes its progress, history, downloads; local files queued for removal | `db.rs:795` `delete_media_item`; `ON DELETE CASCADE` at `db.rs:95-114` |
| Source loss | Likes, history, playlist entries survive folder-scan pruning and offline removal | `db.rs:9943` test; `vehicoule/crates/vehicoule-core/src/downloads.rs:5941` `offline_remove_preserves_saved_media_likes_playlists_history_and_recovers_pending` |
| Read surfaces | Library recent history (limit 50); home resume (12) and recent items derived from history | `vehicoule/crates/vehicoule-core/src/snapshots.rs:62` :695 :805-812 |
| Backup | Export/import include progress and full history; import dedupes on (media_id, started_at_ms, played_ms); 32 MiB cap, schema version checked | `db.rs:3315` `export_backup_json`, :3408 `import_backup_json`, :26-29 |
| Plugin boundary | No history/progress/scrobble methods or capabilities; guests never receive listening data | `vehicoule-plugins/contract/CONTRACT.md:106` method table; `vehicoule-plugins/plugins/ytm/manifest.json` |
| Flutter UI | History feed grouped by day plus Top charts (30d/6mo/1y), paged 40; no delete/clear anywhere; settings hold only theme, language, licenses | `vehicoule/apps/flutter/lib/music/listening_feed.dart`; `apps/flutter/lib/music/library_flow.dart:555`; `apps/flutter/lib/settings/settings_page.dart` |
| FFI | Read-only `music_history`/`shuffle_history`; backup export exposed | `vehicoule/crates/vehicoule-ffi/src/lib.rs:1835` :2183 |
| Blood today | Sessions persist queue plus current positions only (music ms, per-cut video ms, reading passage/page). No listening-history log, no history actions | `vehicoule-blood/core/sessions.blood:287` `SessionData` v1, :304 `Sessions.encode`; `vehicoule-blood/core/reading.blood` `Reading`; `vehicoule-blood/storage/checkpoint.blood:39` `save`; `vehicoule-blood/app/application.blood` |

## Verified gaps

- **G1 No deletion of history or progress in any layer.** No `DELETE FROM play_history` or
  `DELETE FROM playback_progress` exists in `db.rs`; no FFI method, no Flutter UI, no Blood
  action. The only removal path is the `delete_media_item` cascade.
- **G2 No retention bound.** `play_history` is append-only with no cap, while `top_played`
  (`db.rs:3077`), `music_chart` (`db.rs:3030`) and `shuffle_history` (`db.rs:3010`,
  `ORDER BY RANDOM()`) aggregate over it. M3 requires bounded operations on 10,000 mixed
  items (`vehicoule-blood/docs/ROADMAP.md`).
- **G3 Blood has no history model**, although M2 lists history in scope
  (`vehicoule-blood/docs/ROADMAP.md`) and the Rust reference exposes history reads.
- **G4 No privacy mode.** Recording on switch/stop/end/shutdown is unconditional;
  `AppSettings` holds only theme and language (`model.rs`, `AppSettings`), and the Flutter
  settings page has no data controls.

## Suspected risks (code inspection, not executed)

- **R1 Clock dependence.** `upsert_progress_conn` orders writes by wall-clock
  `updated_at_ms`; a backwards clock jump silently drops newer progress until the clock
  catches up.
- **R2 Backup privacy and dedup.** Export copies the full history into any shared backup
  file; the import dedup key (media_id, started_at_ms, played_ms) can collapse two distinct
  identical listens.
- **R3 Scale.** Unbounded history growth degrades the aggregate queries in G2 before M3
  scale tests run.

## Desired corrections

- **C1 History model in Blood core** (owning layer: `vehicoule-blood/core`, coordinated by
  `app/application.blood`; justified by ROADMAP M2). Mirror the verified Rust semantics:
  one entry per load, recorded only when position > 0 or completed, on switch/stop/end;
  pause and error paths save progress only. History stays host-side; the Wasm guest format
  and `vehicoule-plugins/contract/CONTRACT.md` remain unchanged.
  Acceptance (deterministic adapters, `./dev test core`): (a) play 15 s, pause twice —
  progress saved, zero history rows; (b) play to end — exactly one completed entry;
  (c) switch at 42 s — one entry with played_ms = 42000 attributed to the old load only;
  (d) stale load events after switch — ignored, no rows; (e) checkpoint encode/decode
  round-trip preserves history; (f) corrupt or unknown-field payload — `InvalidSession`,
  previous checkpoint untouched.
- **C2 Progress write ordering** (owning layer: core Rust `upsert_progress_conn` and the
  Blood storage adapter). Resolve R1 by ordering progress writes with a local monotonic
  sequence instead of wall clock, or document the clock requirement.
  Acceptance: write progress at T, then at T-1000 — defined outcome (accepted with
  monotonic ordering, or explicitly rejected) covered by a test either way.
- **C3 Retention policy before M3** (owning layer: core + storage adapter; addresses G2/R3).
  Acceptance: seed 10,000+ history rows, run `top_played`/`music_chart`/history paging with
  recorded timings; the policy (cap, window, or aggregate) is a product decision — see below.

## Open product decisions (no requirement source in VISION.md or ROADMAP.md; not invented here)

- **D1 User deletion of history/progress** (G1): none exists anywhere. If adopted, owning
  layer is core with an application action; acceptance must cover deleting one entry,
  clearing a universe, and the error case where the item no longer exists.
- **D2 Privacy mode** (G4): pausing history recording. If adopted, acceptance must verify
  that progress still saves while history rows stop, and that the setting survives restart.
- **D3 History in backups** (R2): whether export includes history, and the dedup key.

Progress retention itself is required by `vehicoule-blood/docs/VISION.md` ("resume later",
per-cut video progress, reading location across reflow) and is already implemented on both
sides; keep it. Source-loss retention (likes/history survive provider or file loss) matches
VISION.md and must be preserved by any deletion design.
