# Blood SDK startup/size benchmark

Reproducible offline macOS benchmark for the unified Blood SDK startup cost and
artifact sizes. Measures cold open+attach and restored-queue startup across
fresh processes using copies of the current `sdk/dist/macos/` artifacts and
isolated temporary checkpoint data.

## Run

From the repository root:

```sh
sh tools/bench/startup/run.sh [--runs N] [--queue-size N] [--keep]
```

- `--runs N` — iterations per scenario (1–20, default 7).
- `--queue-size N` — tracks added to the restore checkpoint via
  `queue.enqueue_many` (1–512, default 50). The default persistent-open
  fixture already seeds 3 entries `[42, 43, 42]`, so the restored queue holds
  N+3 entries.
- `--keep` — keep the temporary directory for inspection.

Requires macOS, Dart (`$HOME/.local/flutter/bin/dart` or `DART` on PATH), and
`/usr/bin/time`. No network, no SDK rebuild. All writes stay in a `mktemp -d`
directory under `/tmp` and are removed on exit unless `--keep` is passed.

## Methodology

The orchestrator (`tools/bench/startup/run.sh`):

1. Copies `libvehicoule_blood.dylib`, `libvehicoule_owner.dylib`, and
   `libvehicoule_providers.dylib` from `sdk/dist/macos/` to an isolated temp
   directory. Original artifact sizes are recorded before copying.
2. Verifies the copied signatures with `codesign --verify --strict`.
3. Seeds a restore checkpoint: one worker process opens a fresh checkpoint,
   connects, attaches, and enqueues `--queue-size` tracks via
   `queue.enqueue_many`. The Blood persistent-open path persists the queue to
   SQLite v5 on every mutating command. This seed run is not timed.
4. Runs `--runs` cold iterations: each spawns a fresh Dart process that opens
   a brand-new checkpoint path (nonexistent file), connects, attaches, and
   closes. The Blood persistent-open path seeds the default 3-entry fixture
   queue `[42, 43, 42]` when the checkpoint does not exist.
5. Runs `--runs` restore iterations: each spawns a fresh Dart process that
   opens the seeded checkpoint, connects, attaches, calls `queue.list` to
   verify the expected queue length, and closes.
6. Each iteration runs under `/usr/bin/time -l` for wall time and peak RSS
   (maximum resident set size). The worker (`tools/bench/startup/bench.dart`)
   also reports internal phase timings (dlopen, owner start, connect, attach,
   queue list, close) as JSON on stdout.
7. The reporter (`tools/bench/startup/report.dart`) computes median and p95
   across iterations for wall time, peak RSS, and each internal phase.

### Scenarios

| Scenario | Checkpoint | Operations measured |
| --- | --- | --- |
| `cold` | Fresh (nonexistent path) | dlopen → `vca_persistent_start` (seeds default 3-entry queue) → `hello` connect → `attach` → close |
| `restore` | Seeded SQLite v5 with N+3 queue entries | dlopen → `vca_persistent_start` (loads checkpoint from disk) → `hello` connect → `attach` → `queue.list` → close |

### What the numbers mean

- **Wall time** is the full process wall clock from `/usr/bin/time`, including
  Dart VM startup, JIT warmup, and the timing wrapper. On this machine the
  Dart VM contributes the large majority (hundreds of ms).
- **Peak RSS** is the maximum resident set size for the whole process,
  including the Dart VM heap. It is not subtracted or attributed to the SDK.
- **Internal phase medians** are measured inside the worker with `Stopwatch`
  and isolate the SDK cost from Dart VM startup. These are the most useful
  numbers for SDK startup analysis.

## Results

Measured on 2026-12-24 on an Apple M5, macOS 27.3 (26C62) arm64, 16 GiB RAM,
10 logical CPUs, Dart 3.14.2, Blood 0.0.22 (#609f4152), commit `c83656e`.
Ten iterations per scenario, `--queue-size 50` (53 restored queue entries).
The machine was shared with other concurrent tasks; wall-time variance reflects
that load.

### Artifact sizes

| Artifact | Bytes | Size |
| --- | ---: | ---: |
| `libvehicoule_blood.dylib` | 6,719,605 | 6.41 MiB |
| `libvehicoule_owner.dylib` | 52,968 | 51.7 KiB |
| `libvehicoule_providers.dylib` | 8,621,408 | 8.22 MiB |
| Seed checkpoint (SQLite v5, 53-entry queue) | 8,192 | 8.0 KiB |

### Cold open+attach (10 runs)

| Metric | Median | p95 | Min | Max |
| --- | ---: | ---: | ---: | ---: |
| Wall time (ms) | 615 | 702 | 540 | 720 |
| Peak RSS (MiB) | 282.23 | 326.90 | 267.4 | 344.55 |

Internal phase medians (ms): dlopen 1.39, owner start 4.67, connect 25.89,
attach 2.99, close 5.13. Total internal: 42.50 ms.

### Restored queue, 53 entries (10 runs)

| Metric | Median | p95 | Min | Max |
| --- | ---: | ---: | ---: | ---: |
| Wall time (ms) | 770 | 1366.5 | 620 | 1380 |
| Peak RSS (MiB) | 331.13 | 337.94 | 267.1 | 339.36 |

Internal phase medians (ms): dlopen 1.52, owner start 5.61, connect 27.13,
attach 3.53, queue list 10.56, close 5.40. Total internal: 59.11 ms.

### Interpretation

The first API exchange took the largest share of the measured internal
time. These JIT runs include first-use compilation. The restore scenario
also reads the queue, so the difference between medians cannot isolate
SQLite overhead. Neither process RSS nor wall time measures Flutter UI
startup. The p95 estimate uses linear interpolation over ten samples.

## Rust baseline availability

**No equivalent Rust baseline exists for the bridge startup path.** The bridge
stack is Blood source compiled to `libvehicoule_blood.dylib` (cdylib) plus a C
owner-thread wrapper (`libvehicoule_owner.dylib`, from `probes/bridge/async.c`)
driven by pure-Dart FFI (`probes/bridge/owner.dart`, `client.dart`). No Rust
implementation of the wire protocol, session owner, or application restore
path exists in this repository or the pinned sibling.

The only Rust component is the provider host (`probes/providers/host/src/`,
shipped as `libvehicoule_providers.dylib`), which implements the `vcp_*` C ABI
for Wasm guest invocation, catalogue verification, and persisted trust. It is
a different subsystem — it does not open Blood sessions, process API v1 wire
commands, or restore application queues — so its startup cost is not comparable
to the bridge startup measured here. No Rust baseline measurement is reported.

## Artifact integrity

The first measurement used ad-hoc signed temporary copies. Changing the
Mach-O install name had invalidated the Blood library signature. The SDK
build now signs each library after that change and verifies it immediately.
The benchmark verifies the copies without modifying them. The acceptance
gate opens the original owner library directly before the Flutter tests.

## Files

| File | Role |
| --- | --- |
| `tools/bench/startup/run.sh` | Orchestrator: copies artifacts, verifies signatures, seeds checkpoint, spawns iterations under `/usr/bin/time -l`, invokes reporter |
| `tools/bench/startup/bench.dart` | Worker: one measurement iteration (cold / seed / restore mode), reports internal phase timings as JSON |
| `tools/bench/startup/report.dart` | Reporter: computes median/p95 from JSONL samples, prints human-readable + JSON summary |
| `tools/bench/startup/merge.dart` | Helper: merges worker JSON with `/usr/bin/time` wall/RSS into one sample line |

## Limitations

- Wall time and peak RSS include the Dart VM, which dominates both metrics.
  Use the internal phase medians for SDK-specific analysis.
- No `purge` or file-cache control: "cold" means fresh process and fresh
  checkpoint path, not cold file cache. First-access dylib paging may inflate
  early iterations.
- Results were collected on a shared machine with concurrent tasks; wall-time
  variance is higher than a dedicated benchmark host would produce.
- The provider host (`libvehicoule_providers.dylib`) is copied and sized but
  not opened during iterations; provider startup is a separate subsystem
  covered by `probes/providers/MEASURE.md`.
- Android artifacts are not measured; this benchmark is macOS-only.
