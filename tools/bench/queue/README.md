# Queue command benchmark: Blood wire bridge vs Rust coordinator

Matched offline microbenchmark of the **actual queue command paths** of both
implementations at queue sizes 100 / 1k / 10k, with warmups, release builds,
repeated runs, medians and p95, per-run wall time and peak RSS, and cross-side
output verification.

## What is measured

Both sides execute the same deterministic operation sequence through their real
public command interface:

| Phase | Blood side | Rust side |
| --- | --- | --- |
| build | `queue.enqueue` × N over the API v1 wire (`vc_wire_send`/`vc_wire_read` C ABI of the bridge cdylib built from `probes/bridge`, dispatching through `app.WireSession` into `vehicoule.Sessions`) | `PlaybackCoordinator::enqueue_end` × N (mpsc command into the actor that owns the crate-private `PlaybackQueue` in `../vehicoule/crates/vehicoule-core`) |
| remove | `queue.remove` (every 3rd entry) | `remove_entry` |
| move | `queue.move` with `before: null` (to end) | `move_entry(entry, len - 1)` |
| shuffle | `queue.mode {shuffle}` on/off cycles | `toggle_shuffle` on/off cycles |
| repeat | `queue.mode {repeat}` all/off cycles | `set_repeat_mode` all/off cycles |
| read | `queue.page` windows (128 rows) | queue snapshot borrow |

Command latency is measured per command: Blood = wire send + read round trip;
Rust = mpsc send until the actor publishes the resulting queue snapshot (watch
channel). The Rust actor also rebuilds an O(N) queue snapshot and session
checkpoint per mutation and persists checkpoints to SQLite asynchronously
(in-memory store here); that async persistence is inside process wall time and
RSS but outside the send-to-publish latency.

The sequence ends with a full read-back verified **exactly** against a locally
mirrored expected order, plus an FNV-1a checksum over the track-id order that
must match across sides. Any semantic divergence fails the run loudly.

## Why these interfaces

- The Blood queue (`core/sessions.blood`) is only reachable from a package that
  depends on the `vehicoule` workspace member, and Blood refuses package paths
  outside the workspace (membership, real directories, no symlinks). Under the
  "only new `tools/bench/queue/` files" constraint no new Blood package can depend
  on core, so the benchmark drives the **existing** bridge cdylib C ABI instead —
  the same command path the Flutter shell uses. No Blood source is copied or
  reimplemented.
- The Rust `PlaybackQueue` is `pub(crate)`; the only public mutation path is
  `PlaybackCoordinator`. The sibling checkout is read-only for this task, so the
  benchmark drives the coordinator with a stub backend/gateway and an in-memory
  `LibraryStore`.

Both sides are therefore measured at their real **command-path** layer, not at
the pure data-structure layer. See `docs/core/queue-benchmark.md` for the
honest limits of that comparison.

## Running

```sh
sh tools/bench/queue/run.sh                      # defaults: 7 runs, 2 warmups, sizes 100 1000 10000
sh tools/bench/queue/run.sh --runs 3 --sizes "100 1000"
sh tools/bench/queue/run.sh --dylib /path/to/prebuilt.dylib   # skip the source build
```

Requirements: macOS, `/usr/bin/time -l`, python3, cargo, the pinned Blood
toolchain. Everything is offline (`BLOOD_OFFLINE=1`, `cargo --offline --locked`
with the committed `rust/Cargo.lock`, `CARGO_BUILD_JOBS=2`). All temporary
artifacts (cargo target dir, dylib copy, per-run outputs, `report.json`) live in
one `mktemp` directory removed on exit unless `--keep` is passed. The shared
checkouts are only read, except the content-addressed `.blood` build cache that
any blood build updates.

The Blood dylib is built from `probes/bridge` into the temp dir by default. With
`--dylib PATH` a prebuilt copy is used instead; the copy is re-signed ad-hoc
because this managed Mac SIGKILLs processes that load a dylib whose code
signature was invalidated after signing (observed with the shared
`sdk/dist/macos` copy).

## Outputs

- One JSON line per measured run on the driver's stdout (per-phase `n`,
  `wall_us`, `median_us`, `p95_us`, `min_us`, `max_us`, `mean_us`; read
  `count`, `checksum`, `verify`).
- `run.sh` aggregates across runs: per side and size, process wall median/p95,
  peak RSS median/max, per-phase wall and command-latency medians/p95, and the
  cross-side checksum comparison. Full data in `<tmp>/report.json`.
- Percentiles use the nearest-rank method over sorted samples; across-run
  statistics are medians/p95 over the per-run values.

## Limits (summary; full list in docs/core/queue-benchmark.md)

- Command-path layers differ (JSON wire round trip vs in-process actor mpsc +
  snapshot publish); pure data-structure comparison is not externally reachable
  on either side under the task constraints.
- Shuffle order itself is not comparable: Blood seeds its Fisher-Yates from
  `session ^ request_id`, Rust uses UUIDv4 OS entropy. Only the restored order
  after shuffle-off is verified (exactly, via the final read-back).
- Rust `next`/`previous` traversal is not measured: it requires the full playback
  load machinery (backend load confirmation, resolution), which would measure the
  playback pipeline rather than the queue.
- Single shared machine, sequential runs; concurrent checkouts tasks can add
  noise. Process wall includes the `/usr/bin/time` wrapper (~1 ms).
