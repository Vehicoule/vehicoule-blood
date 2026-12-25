# Performance audit

Scope: benchmark evidence, large mixed-library workloads, algorithmic complexity, and missing measurable budgets. Baseline checkouts per [inventory](../inventory.md). M3 requires "bounded operations on 10,000 mixed items. Record timings and memory" ([ROADMAP.md](../ROADMAP.md)); M9 requires "performance budgets." No timing or memory budget is enforced anywhere in any checkout.

## Observed behavior (verified by code inspection)

| # | Layer | Path:Symbol | Observation |
|---|-------|-------------|-------------|
| 1 | Blood core | `core/perf_tests.blood` — `@budget(max_heap_allocs: 0, max_buffer_copies: 0)` on `read_rows` | Allocation budget exists (zero heap allocs, zero buffer copies) for reading a 1,000-entry playlist. No time budget. |
| 2 | Blood core | `core/perf_tests.blood` — `bench_playlist_10k`, `bench_playback_position` | Benchmarks exist for 10k playlist read and position update. Homogeneous data (all tracks, one playlist), not mixed media. |
| 3 | Blood app | `app/application_tests.blood:69` — `bench_favorites_10k` | 10k favorite-count benchmark. No time or memory assertion. |
| 4 | Blood core | `core/sessions.blood:198` — `index_of_entry` | O(n) linear scan. Called by `Queue.next` (line 206), `Sessions.move_entry` (line 244), `Queue.shuffle` (line 230). Each playback advance at 10k queue entries is O(n). |
| 5 | Blood core | `core/library.blood:100` — `remove_row` | Uses `Vec.retain`, O(n) per removal. |
| 6 | Blood core | `core/library.blood:113` — `move_row` | Adjacent-swap loop, O(n) worst case per move. |
| 7 | Blood core | `core/catalog.blood:47` — `Catalog.resolve` | Iterates all sources per item, O(k) where k = sources per item. |
| 8 | Blood storage | `storage/checkpoint.blood` — `save` | Full JSON encode of library + sessions, then DELETE + INSERT in one transaction. Whole-checkpoint rewrite per save. ARCHITECTURE.md notes: "keep it off the frame path." |
| 9 | Rust core | `crates/vehicoule-core/src/playback/queue.rs:154` — `position_of` | O(n) linear scan over `slots`. |
| 10 | Rust core | `crates/vehicoule-core/src/playback/queue.rs:238` — `remove_at` | `Vec::remove` (O(n) memmove) + `unshuffled_order.retain` (O(n)). |
| 11 | Rust core | `crates/vehicoule-core/src/playback/queue.rs:277` — `move_item` | `Vec::remove` + `Vec::insert`, both O(n). |
| 12 | Rust core | `crates/vehicoule-core/src/matcher.rs:921` — `normalized_levenshtein` | O(n·m) DP per candidate pair. `rank_candidates` (line 59) scores every candidate. |
| 13 | Rust core | `crates/vehicoule-core/tests/matcher_benchmark.rs` | 306-track fixture; asserts >= 97% auto-accept and < 0.5% false-accept. Accuracy gate, not a timing gate. |
| 14 | Rust core | `crates/vehicoule-core/tests/offline_page_scale.rs` | Seeds up to 5,000 real files; prints wall-clock timings. Header states timings are "observational evidence only and never gated." |
| 15 | Rust core | `crates/vehicoule-core/src/db.rs:32` — `MAX_BACKUP_JSON_BYTES` | 32 MiB cap on JSON backup import. `TITLE_BUCKET_BACKFILL_BATCH_SIZE: 512` (line 33). |
| 16 | Rust host | `crates/vehicoule-plugins-host/src/preflight.rs` — `Limits::default()` | Wasm caps: 8 MiB module, 16 MiB memory (256 pages), 250M fuel, 12 HTTP calls, 2 MiB response. |
| 17 | Rust host | `crates/vehicoule-plugins-host/src/runtime.rs:28-31` | `DEFAULT_CALL_TIMEOUT: 15s`, `MAX_CONCURRENT_INSTANCES: 4`, `MAX_POOLED_INSTANCES: 2`. |
| 18 | Plugins | `vehicoule-plugins/contract/CONTRACT.md` §2 | Wasm guest format: preflight before instantiation, `vehicoule_invoke: () -> i32` export, bounded memory/table/imports. Retained per D28. |
| 19 | Plugins | `vehicoule-plugins/conformance/runner/src/main.rs` | Pure-Rust offline conformance runner using wasmi. Replays recorded HTTP exchanges; no timing gates. |
| 20 | Blood probe | `probes/wasm/check.mjs` | Single Extism callback check. No fuel, memory, or time measurement. |

## Gaps vs suspected risks

| # | Type | Finding | Evidence |
|---|------|---------|----------|
| G1 | Verified gap | No timing budget exists in any layer. M3/M9 exit criteria are unmeasurable today. | `offline_page_scale.rs` header: "never gated"; `perf_tests.blood` budgets allocations only. |
| G2 | Verified gap | No memory budget exists for the 10,000 mixed-item workload. M3 explicitly requires recording memory. | No `max_memory` or equivalent annotation in any `.blood` file; no memory assertion in any Rust test. |
| G3 | Verified gap | No mixed-media (music + video + books) benchmark at scale. Existing 10k benchmarks use homogeneous track-only data. | `perf_tests.blood` `populate()` inserts only `Recording` items; `bench_favorites_10k` same. |
| G4 | Verified gap | O(n) queue operations (`index_of_entry`, `remove_row`, `move_row` in Blood; `position_of`, `remove_at`, `move_item` in Rust) have no scale test. At 10k entries, a single `next()` during playback scans 10k slots. | `sessions.blood:198-213`, `library.blood:100-131`, `queue.rs:154,238,277`. |
| G5 | Verified gap | Checkpoint save is a full rewrite (encode + DELETE + INSERT). No incremental or bounded-size save path. Cost grows linearly with library size. | `storage/checkpoint.blood` `save`; ARCHITECTURE.md: "rewrites the whole checkpoint." |
| G6 | Suspected risk | `normalized_levenshtein` is O(n·m) per candidate pair. Matching a 10k-item import against provider candidates could be O(10k · candidates · title_length²). No scale benchmark exists beyond 306 tracks. | `matcher.rs:921-940`; `matcher_benchmark.rs` uses 306 tracks. |
| G7 | Suspected risk | Blood Wasm probe (`probes/wasm/check.mjs`) does not enforce fuel, memory, or time limits. The Rust host defines `Limits` but the Blood runtime integration is undemonstrated. | `check.mjs` (17 lines, single callback); `preflight.rs` `Limits`; ARCHITECTURE.md: "Full conformance requires the real host." |
| G8 | Suspected risk | `Catalog.resolve` is O(k) per item. Rendering a 10k-item library where each item has multiple sources could degrade if `k` grows. No benchmark covers multi-source resolution at scale. | `catalog.blood:47-63`; `perf_tests.blood` links exactly one source per item. |

## Desired corrections

| # | Correction | Owning layer | Deterministic acceptance scenario |
|---|-----------|--------------|-----------------------------------|
| C1 | Define numeric time and memory budgets for M3's 10,000 mixed-item workload. Record baseline timings before setting thresholds. | Core + App (Blood) | Populate 10,000 items across music, video, and books with deterministic fixtures. Assert total heap bytes stay under a recorded ceiling. Assert full-library read completes within a recorded time bound. Errors: budget exceeded fails the test with actual vs limit. |
| C2 | Add scale benchmarks for queue operations: `next()`, `move_entry()`, `remove_entry()` at 10k entries. | Core (Blood) `core/sessions.blood` | Build a 10k-entry queue. Measure `Queue.next` from first, middle, last. Measure `move_entry` from first to last. Measure `remove_entry` at position 0. Assert each completes within a recorded bound. Errors: operation on missing entry returns `false` without mutation. |
| C3 | Add a mixed-media benchmark: 10k items split across music tracks, video cuts, and book editions, each with sources, favorites, and progress. | Core + App (Blood) | Populate deterministic mixed fixture. Read all rows, resolve all sources, count favorites. Assert zero heap allocations (extending the existing `@budget` pattern) and record wall-clock. Errors: resolve on item with no sources returns `.None`; disabled provider stream is skipped. |
| C4 | Add a checkpoint save/load scale test at 10k items. Measure encode time, transaction time, and file size. | Storage (Blood) `storage/checkpoint.blood` | Save a 10k-item checkpoint. Load it in a fresh process. Assert round-trip identity. Record timings. Errors: corrupt JSON returns `Corrupt`; unsupported version returns `Unsupported`; missing file returns `NotFound`. |
| C5 | Add a matcher scale benchmark beyond 306 tracks (e.g., 10k targets against 10 candidates each). Record per-target time. | Rust core `crates/vehicoule-core/src/matcher.rs` | Extend `matcher_benchmark.rs` or add a new fixture at 10k tracks. Assert accuracy targets still hold (>= 97% / < 0.5%). Record wall-clock per 1k targets. Errors: empty candidate list returns `NoMatch`. |
| C6 | Define fuel, memory, and time budgets for Blood-hosted Wasm guests, mirroring `preflight.rs` `Limits`. | Plugins host (Rust) + Blood probe | Run a conformance guest under the Blood host with enforced limits. Assert a guest exceeding fuel is stopped. Assert a guest exceeding memory is rejected at preflight. Errors: preflight rejection, fuel exhaustion, timeout each return a distinct error. |
| C7 | Add a multi-source resolution benchmark: items with 1, 4, and 16 sources each at 10k items. | Core (Blood) `core/catalog.blood` | Populate items with varying source counts. Measure `Catalog.resolve` across all items. Assert time scales linearly with total source count, not item count squared. Errors: `SourceConflict` on duplicate link with different item. |

## Notes

- Wasm guest format is retained per D28 ([DECISIONS.md](../DECISIONS.md)). All corrections preserve the existing contract (`CONTRACT.md` §2) and signed catalog.
- Legacy defects are not copied forward: the Rust O(n) `position_of`/`remove_at`/`move_item` patterns are documented as observations (#9-11), not endorsed as targets. Blood's `index_of_entry` O(n) scan (#4) is the same shape and should be evaluated for replacement (e.g., entry-to-index map) before M3.
- The Rust `offline_page_scale.rs` pattern of printing timings without gating is explicitly insufficient for M3/M9 exit criteria.
