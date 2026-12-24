# Queue command benchmark: Blood wire bridge vs Rust coordinator

The measurements below predate the SDK signing fix. The macOS SDK build now signs and verifies all libraries after the final install-name changes. The benchmark can still re-sign a temporary copy of a prebuilt library.

Matched offline microbenchmark of the **actual queue command paths** of both
implementations at queue sizes 100 / 1k / 10k: warmups, release builds,
repeated runs with medians and p95, per-run wall time and peak RSS, and
cross-side output verification. Tooling lives in
[tools/bench/queue](../../tools/bench/queue/README.md); reproduce with
`sh tools/bench/queue/run.sh`. Raw aggregation of the run recorded here:
[tools/bench/queue/results-2026-12-24.json](../../tools/bench/queue/results-2026-12-24.json).

Measured 2026-12-24 on Apple M5, macOS 27.3 (26C62), 16 GiB, arm64;
`vehicoule-blood` @ `47c5ab7` (branch `core-first/foundation`, shared checkout
with concurrent tasks), `vehicoule` @ `2f991b8c`; Blood 0.0.22 (`#609f4152`),
rustc/cargo 1.100.1. The host carried variable load from concurrent checkout
tasks during the run (load average peaked near 9), so absolute numbers carry
noise; the scaling shape and the output checksums are the robust findings.
Observations from one host, not production targets.

## Run

```sh
sh tools/bench/queue/run.sh                      # 7 runs, 2 warmups, sizes 100 1000 10000
sh tools/bench/queue/run.sh --runs 3 --sizes "100 1000"
sh tools/bench/queue/run.sh --dylib /path/to/prebuilt.dylib   # skip the Blood source build
```

Requires macOS, `/usr/bin/time -l`, python3, cargo, and the pinned Blood
toolchain. Fully offline: `BLOOD_OFFLINE=1`, `cargo build --release --offline
--locked` with the committed `rust/Cargo.lock`, `CARGO_BUILD_JOBS=2`. All
temporary artifacts (cargo target dir, dylib, per-run outputs, `report.json`)
live in one `mktemp` directory removed on exit unless `--keep` is passed. The
shared checkouts are only read, except the content-addressed `.blood` build
cache that any blood build updates.

## What is measured

Both sides execute the same deterministic operation sequence through their real
public command interface:

| Phase | Blood side | Rust side |
| --- | --- | --- |
| build | `queue.enqueue` × N over the API v1 wire (`vc_wire_send`/`vc_wire_read` C ABI of the bridge cdylib built from `probes/bridge`, dispatching through `app.WireSession` into `vehicoule.Sessions`) | `PlaybackCoordinator::enqueue_end` × N (mpsc command into the actor owning the crate-private `PlaybackQueue` in `../vehicoule/crates/vehicoule-core`) |
| remove | `queue.remove`, every 3rd entry of the built order | `remove_entry` |
| move | `queue.move` with `before: null` (move to end), first K remaining entries one at a time | `move_entry(entry, len - 1)` |
| shuffle | `queue.mode {shuffle: true/false}` cycles | `toggle_shuffle` cycles |
| repeat | `queue.mode {repeat: "all"/"off"}` cycles | `set_repeat_mode(All/Off)` cycles |
| read | `queue.page` windows of 128 rows (`MAX_BROWSE_PAGE`; the wire reply cap is 65,536 bytes) | queue snapshot borrow (single in-process read, no command) |

Command latency is measured per command: Blood = wire send + read round trip;
Rust = mpsc send until the actor publishes the resulting queue snapshot (watch
channel). The Rust actor additionally rebuilds a full O(N) queue snapshot and an
O(N) session checkpoint on every mutation and persists checkpoints to SQLite
asynchronously (in-memory store in this benchmark); that async persistence is
inside process wall time and RSS but outside the send-to-publish latency.

The sequence ends with a full read-back verified **exactly** against a locally
mirrored expected order, plus an FNV-1a checksum over the track-id order that
must match across sides. Any semantic divergence fails the run loudly
(non-zero exit, `FAILURE` lines in the summary).

## Why these interfaces

- **Blood**: the queue lives in `core/sessions.blood` (package `vehicoule`, a
  workspace member). Blood refuses a new package under `tools/bench/queue/`
  from depending on it: bare member deps require workspace membership
  ("dependency 'vehicoule' is not a workspace member"), `.Path` deps require
  both packages in a workspace at their common ancestor (the root
  `workspace.blood`, which this task may not edit), nested workspaces reject
  members outside their directory, and symlinked package paths are refused
  outright. Under the "only new `tools/bench/queue/` files" constraint, no new
  Blood package can reach core, so the benchmark drives the **existing** bridge
  cdylib C ABI — the same command path the Flutter shell uses. No Blood source
  is copied or reimplemented.
- **Rust**: `PlaybackQueue` is `pub(crate)`; the only public mutation path is
  `PlaybackCoordinator`, and the sibling checkout is read-only for this task.
  The benchmark therefore drives the coordinator with a stub
  `PlaybackBackend`/`ProviderGateway` and an in-memory `LibraryStore`.
- **Consequence**: both sides are measured at their real **command-path**
  layer, not at the pure data-structure layer. A pure-op comparison would need
  adding `tools/bench/queue` to the root `workspace.blood` members (Blood side)
  and an in-crate bench target in the sibling repo (Rust side) — both outside
  this task's write scope.

## Methodology

- **Sequence** (identical on both sides): enqueue track ids 1..N one command at
  a time; remove the entries at positions 0, 3, 6, ... of the built order; move
  the first min(100, remaining−1) remaining entries to the end one at a time;
  10 shuffle on/off cycles; 10 repeat all/off cycles; read the full order back.
  A local mirror of the expected order is the ground truth for the final
  exact-match verification.
- **Warmups**: 2 discarded process runs per side and size, plus an in-process
  warmup inside each run (separate wire session on the Blood side, separate
  coordinator instance on the Rust side) so the measured session/queue starts
  empty and cold-start costs stay out of the samples.
- **Release builds**: the Blood bridge cdylib is built from `probes/bridge`
  (`blood build bridgeprobe.open_session --emit cdylib`, release by default)
  into the temp dir; the Rust driver is `cargo build --release --offline
  --locked` with `CARGO_BUILD_JOBS=2` and an isolated `CARGO_TARGET_DIR`.
- **Repeats and statistics**: 7 measured runs per side and size; per-command
  samples within a run; nearest-rank percentiles; across-run median and p95 of
  per-run values. Process wall is measured with `date +%s%N` around
  `/usr/bin/time -l` (macOS `time` prints real time only at centisecond
  precision; the wrapper adds ~1 ms); peak RSS is `maximum resident set size`
  from `time -l`.
- **Blood dylib provenance**: built from the shared working tree at run time
  (the run recorded here built cleanly on 2026-12-24 ~17:00, after a concurrent
  task's in-progress edit to `app/wire_session.blood` had landed). With
  `--dylib PATH` a prebuilt copy is used and re-signed ad-hoc, because this
  managed Mac SIGKILLs any process that loads a dylib whose code signature was
  invalidated after signing (observed with the shared `sdk/dist/macos` copy;
  `codesign -v` reports "invalid signature").

## Results

Process wall (s) and peak RSS (MiB), medians over 7 runs:

| side | size | wall med | wall p95 | RSS med | RSS max |
| --- | ---: | ---: | ---: | ---: | ---: |
| blood | 100 | 0.008 | 0.009 | 4.1 | 4.1 |
| blood | 1000 | 0.016 | 0.016 | 4.5 | 4.5 |
| blood | 10000 | 0.106 | 0.118 | 6.2 | 6.2 |
| rust | 100 | 0.015 | 0.016 | 6.4 | 6.4 |
| rust | 1000 | 0.066 | 0.068 | 8.6 | 8.8 |
| rust | 10000 | 3.375 | 3.686 | 30.3 | 31.9 |

Phase wall time (µs, median / p95 across runs) and per-command latency (µs,
median of per-run medians; p95 column is the median of per-run p95s):

| side | size | phase | n | wall med | wall p95 | cmd med | cmd p95 |
| --- | ---: | --- | ---: | ---: | ---: | ---: | ---: |
| blood | 100 | build | 100 | 535 | 565 | 2.5 | 4.3 |
| blood | 100 | remove | 34 | 195 | 216 | 3.0 | 3.9 |
| blood | 100 | move | 65 | 399 | 513 | 3.1 | 4.1 |
| blood | 100 | shuffle_on | 10 | 48 | 57 | 2.6 | 5.4 |
| blood | 100 | shuffle_off | 10 | 43 | 58 | 2.4 | 3.2 |
| blood | 100 | repeat_all | 10 | 41 | 53 | 2.5 | 2.8 |
| blood | 100 | repeat_off | 10 | 43 | 49 | 2.4 | 2.6 |
| blood | 100 | read | 1 | 43 | 50 | 13.1 | 13.1 |
| blood | 1000 | build | 1000 | 4,878 | 5,088 | 2.5 | 3.1 |
| blood | 1000 | remove | 334 | 2,000 | 2,177 | 3.5 | 4.4 |
| blood | 1000 | move | 100 | 588 | 623 | 3.4 | 4.2 |
| blood | 1000 | shuffle_on | 10 | 59 | 63 | 3.4 | 7.6 |
| blood | 1000 | shuffle_off | 10 | 42 | 46 | 2.4 | 3.1 |
| blood | 1000 | repeat_all | 10 | 43 | 73 | 2.4 | 2.9 |
| blood | 1000 | repeat_off | 10 | 42 | 48 | 2.4 | 3.1 |
| blood | 1000 | read | 6 | 261 | 282 | 10.9 | 15.9 |
| blood | 10000 | build | 10000 | 47,046 | 59,000 | 2.5 | 3.1 |
| blood | 10000 | remove | 3334 | 47,175 | 47,691 | 9.1 | 11.7 |
| blood | 10000 | move | 100 | 1,167 | 1,780 | 7.1 | 11.0 |
| blood | 10000 | shuffle_on | 10 | 142 | 155 | 11.9 | 16.0 |
| blood | 10000 | shuffle_off | 10 | 44 | 50 | 2.5 | 3.5 |
| blood | 10000 | repeat_all | 10 | 41 | 43 | 2.4 | 2.9 |
| blood | 10000 | repeat_off | 10 | 41 | 50 | 2.4 | 2.6 |
| blood | 10000 | read | 53 | 2,333 | 2,402 | 9.5 | 15.5 |
| rust | 100 | build | 100 | 1,172 | 1,292 | 9.8 | 16.0 |
| rust | 100 | remove | 34 | 418 | 464 | 11.0 | 20.0 |
| rust | 100 | move | 65 | 795 | 965 | 9.8 | 16.7 |
| rust | 100 | shuffle_on | 10 | 260 | 292 | 24.6 | 29.3 |
| rust | 100 | shuffle_off | 10 | 156 | 170 | 14.5 | 19.9 |
| rust | 100 | repeat_all | 10 | 107 | 133 | 9.7 | 15.2 |
| rust | 100 | repeat_off | 10 | 107 | 126 | 9.5 | 14.9 |
| rust | 100 | read | 1 | 0.7 | 1.2 | 0.7 | 0.7 |
| rust | 1000 | build | 1000 | 32,955 | 34,352 | 23.4 | 43.6 |
| rust | 1000 | remove | 334 | 13,355 | 13,772 | 38.8 | 55.2 |
| rust | 1000 | move | 100 | 3,887 | 4,313 | 25.6 | 43.4 |
| rust | 1000 | shuffle_on | 10 | 1,672 | 1,849 | 159.6 | 188.4 |
| rust | 1000 | shuffle_off | 10 | 623 | 702 | 57.7 | 84.1 |
| rust | 1000 | repeat_all | 10 | 314 | 430 | 31.2 | 38.9 |
| rust | 1000 | repeat_off | 10 | 320 | 448 | 31.5 | 39.5 |
| rust | 1000 | read | 1 | 7.3 | 7.8 | 7.3 | 7.3 |
| rust | 10000 | build | 10000 | 2,306,651 | 2,557,550 | 150.8 | 286.0 |
| rust | 10000 | remove | 3334 | 1,011,697 | 1,070,433 | 292.3 | 398.5 |
| rust | 10000 | move | 100 | 35,443 | 39,463 | 244.9 | 302.0 |
| rust | 10000 | shuffle_on | 10 | 17,458 | 19,169 | 1,741.8 | 1,816.6 |
| rust | 10000 | shuffle_off | 10 | 6,963 | 7,806 | 688.4 | 823.4 |
| rust | 10000 | repeat_all | 10 | 2,121 | 2,373 | 198.4 | 266.7 |
| rust | 10000 | repeat_off | 10 | 2,241 | 2,507 | 214.4 | 267.1 |
| rust | 10000 | read | 1 | 62.9 | 67.1 | 62.9 | 62.9 |

Output verification (final queue order after the full sequence; FNV-1a over
track ids in order):

| size | blood checksum | rust checksum | count | result |
| ---: | --- | --- | ---: | --- |
| 100 | `29ed702547c797c4` | `29ed702547c797c4` | 66 / 66 | MATCH |
| 1000 | `cc694175389ade3f` | `cc694175389ade3f` | 666 / 666 | MATCH |
| 10000 | `e426dd1c1d6ab5fb` | `e426dd1c1d6ab5fb` | 6666 / 6666 | MATCH |

Every run also verified its read-back exactly against the locally mirrored
expected order (`verify: ok` in all 42 measured runs; no failures in
`results-2026-12-24.json`).

## Findings

1. **Output parity.** Both queue implementations produce byte-identical queue
   orders after the same command sequence at all three sizes — build, every-3rd
   removal, move-to-end rotations, shuffle on/off (order restored exactly after
   shuffle-off on both sides), and repeat cycles. The wire-level Blood path and
   the coordinator-level Rust path agree semantically on everything measured.
2. **Blood command latency is nearly flat in queue size.** Median `enqueue`
   stays at 2.5 µs from 100 to 10k entries (wire round trip included); `remove`
   grows from 3.0 to 9.1 µs (the Blood queue removes with an O(N) `retain` over
   the order vector); shuffle-on grows to 11.9 µs at 10k (O(N) Fisher-Yates plus
   the order clone). Build wall scales roughly linearly: 0.5 ms → 4.9 ms →
   47 ms.
3. **Rust command latency grows with queue size.** Median `enqueue_end` goes
   9.8 → 23.4 → 150.8 µs and build wall grows superlinearly: 1.2 ms → 33 ms →
   2,307 ms (≈ O(N²) total). The cause is in the actor, not the queue
   data structure: every mutation publishes a full O(N) `QueueSnapshot`
   (`to_snapshot` clones every entry) and rebuilds an O(N) session checkpoint
   (`session_queue()`), both synchronously in the actor before the publish this
   benchmark waits for. Shuffle-on at 10k costs 1.74 ms median per command for
   the same reason. Peak RSS grows to 30 MiB at 10k (snapshot + checkpoint
   copies), versus 6.2 MiB on the Blood side.
4. **Read paths are not layer-equivalent.** Blood reads through 128-row wire
   pages (53 round trips at 10k, 9.5 µs median per page); Rust reads one
   in-process snapshot borrow (63 µs at 10k, dominated by the O(N) clone). The
   read-phase numbers should not be compared directly.

## Limits

- **Command-path layers differ.** Blood is measured through a JSON wire round
  trip (encode → dispatch → app action → queue op → encode reply); Rust through
  an in-process mpsc command plus snapshot publish. This is not a pure
  data-structure comparison, and a pure one is not externally reachable under
  this task's constraints (see "Why these interfaces"). The Blood numbers
  include JSON and wire overhead the Rust numbers do not have an equivalent of;
  the Rust numbers include actor scheduling and O(N) publish work the Blood
  dispatch does not do per command.
- **Shuffle order itself is not comparable.** Blood seeds its Fisher-Yates with
  `session ^ request_id` (deterministic per command); Rust uses UUIDv4 OS
  entropy. Only the order restored after shuffle-off is verified (exactly, via
  the final read-back), not the shuffled order.
- **Traversal (`next`/`previous`) is not measured.** On the Rust side it
  requires the full playback load machinery (backend load confirmation,
  resolution), which would measure the playback pipeline rather than the queue;
  it was left out on both sides for equivalence.
- **Rust persistence is in-memory.** The stub uses `LibraryStore::
  open_in_memory()`; the actor's asynchronous session-checkpoint writes (serde +
  SQLite) still run and are inside process wall/RSS but outside the
  send-to-publish command latency. A disk-backed store would add I/O to wall
  time. `progress_persist_interval` is disabled (no playback occurs).
- **Shared, loaded host.** Runs are sequential on one machine that carried
  concurrent checkout tasks (load average peaked near 9 during the run); absolute
  numbers carry noise and the 10k Rust runs are the most exposed. Process wall
  includes the `/usr/bin/time` wrapper (~1 ms). macOS only (`time -l`).
- **Blood dylib provenance.** The default build compiles the shared working
  tree, which may contain other tasks' in-progress edits (one such edit
  temporarily broke the build during this task; it landed before the recorded
  run). `--dylib` prebuilt copies are re-signed ad-hoc because this managed Mac
  kills loaders of invalidly-signed dylibs; the re-sign changes only the
  signature, not code bytes, and every run verifies protocol outputs.
- **Wire caps shape the Blood read path.** Replies are capped at 65,536 bytes
  and pages at 128 rows (`MAX_BROWSE_PAGE`), so full-queue reads at 10k require
  53 page commands; a single `queue.list` at 10k would exceed the reply cap.

## Reproduce

```sh
sh tools/bench/queue/run.sh --keep    # prints the temp dir with report.json and per-run JSON
```

Artifacts: [tools/bench/queue/run.sh](../../tools/bench/queue/run.sh)
(orchestrator), the driver in
[tools/bench/queue/rust](../../tools/bench/queue/rust/Cargo.toml)
(`src/main.rs`, `src/sequence.rs`, `src/blood.rs`, `src/rust_side.rs`, pinned
`Cargo.lock`), [tools/bench/queue/README.md](../../tools/bench/queue/README.md),
and the recorded aggregation
[tools/bench/queue/results-2026-12-24.json](../../tools/bench/queue/results-2026-12-24.json).
