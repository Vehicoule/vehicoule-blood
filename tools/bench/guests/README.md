# Matched offline recorded-fixture guest benchmark

Compares Blood-built and Rust-built Vehicoule Wasm guests on the same engine,
workload and recorded fixtures, per decision D06 ("hold the engine and workload
fixed and record guest size separately"). Reports module size, latency, fuel
and memory resource use, output validation and cross-guest output differences.

## Layout

| Path | Role |
| --- | --- |
| `run.sh` | Driver: copies the existing guest binaries and recorded fixtures into a temporary directory, builds the runner offline, runs every guest in fresh processes and merges the reports. Read-only against the shared checkouts. |
| `workload.json` | The matched workload (specVersion 1): guest list, per-invocation fuel budget, iterations and the operation list with exact request envelopes and validation expectations. |
| `runner/` | `vehicoule-guest-bench`, a wasmi 2.0.4 runner (pinned `Cargo.lock`). Implements the same `extism:host/env` host ABI, exchange matching and host limits as the reference conformance runner and the error-path runner. No real network I/O: every `http_request` is answered from the recorded exchanges. |

## Guests under test (existing binaries, never rebuilt here)

| Label | Binary | Source checkout |
| --- | --- | --- |
| `rust-lrclib-0.3.0` | `catalog/dist/org.vehicoule.lrclib-0.3.0.wasm` | `vehicoule-plugins` at pinned revision `5e7bdd4` (verified against `catalog/index.json` size + SHA-256) |
| `blood-lrclib-0.3.1` | `plugins/lrclib/lrclib.wasm` | `vehicoule-plugins-blood` (manifest declares 0.3.1) |
| `rust-ytm-0.4.1` | `catalog/dist/org.vehicoule.ytm-0.4.1.wasm` | `vehicoule-plugins` at pinned revision `5e7bdd4` (verified against `catalog/index.json`) |
| `blood-ytm-0.5.0` | `plugins/ytm/ytm.wasm` | `vehicoule-plugins-blood` (manifest declares 0.5.0, wire 1.2) |

Both checkouts must carry byte-identical `conformance/fixtures/*/recorded.json`;
`run.sh` verifies this before running.

## Run

```sh
sh tools/bench/guests/run.sh
```

Controls: `BENCH_RUNS` (fresh processes per guest, default 3),
`BENCH_ITERATIONS` (calls per operation per process, default 9: 1 cold + 8 warm),
`BENCH_TIMEOUT` (seconds per measured process, default 120),
`VEHICOULE_PLUGINS` / `VEHICOULE_PLUGINS_BLOOD` (sibling checkout paths).

Requirements: macOS (`/usr/bin/time -l`), cargo with the pinned crates in the
local offline cache, python3, shasum, `gtimeout` or `timeout`. No network, no
credentials, no guest or SDK rebuild.

## Method notes

- One guest per process; each process compiles the module (`Module::new`,
  wasmi default `LazyTranslation` mode), instantiates once, then runs every
  operation of that guest's plugin: the first call is "cold" (includes lazy
  compilation of reached functions), the rest are "warm".
- Fuel is metered per invocation against the 250,000,000 budget shared with
  both conformance runners; the report records fuel consumed per call.
- Host limits enforced during the run (same values as both runners): 8 MiB
  module, 256 memory pages, 16,384 funcref table elements, 12 host HTTP calls
  per invocation, 8 MiB live host blocks, 2 MiB per HTTP response body.
- Validation per call: exit code 0, JSON envelope shape, expected `ok` /
  error code, required result fields, deep subset match and minimum array
  lengths; warm calls must reproduce the cold call's output bytes
  (determinism check).
- `merge` aggregates repeats (medians), compares cold-call envelopes across
  guests of the same plugin (exact equality plus a path-level diff) and prints
  markdown tables. Exit code 1 on any validation failure.
- Optional null fields are omitted from requests where one guest rejects
  explicit JSON null (the Blood ytm search parser rejects `"locale": null`
  while the Rust reference accepts it); both guests accept omitted optional
  fields per the contract's default semantics, so the matched request bytes
  stay identical for both.

Results are recorded in [docs/core/guest-benchmark.md](../../../docs/core/guest-benchmark.md).
