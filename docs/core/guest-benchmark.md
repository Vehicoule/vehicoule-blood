# Guest benchmark: Blood vs Rust Wasm metadata guests

The measurements below predate the search locale compatibility fix. The current Blood YTM parser accepts a missing or null locale and rejects other non-string values. The recorded reference-runner result describes the earlier module. Full reference conformance has not been re-established.

Matched offline recorded-fixture benchmark comparing Blood-built and Rust-built
Vehicoule Wasm guests on the same engine, workload and fixtures. Built for
decision [D06](../DECISIONS.md#d06) ("hold the engine and workload fixed and
record guest size separately"). Tooling lives in
[tools/bench/guests](../../tools/bench/guests/README.md); reproduce with
`sh tools/bench/guests/run.sh`.

Measured 2026-12-24 on Apple M5, macOS 27.3, 16 GiB, 10 CPUs;
`vehicoule-blood` @ `9c253c8`, `vehicoule-plugins` @ pinned `5e7bdd4`,
`vehicoule-plugins-blood` @ `88b8dc5`. Observations from one host, not
production targets.

## Guests under test

Existing binaries, copied unmodified (no guest or SDK rebuild). The Rust
guests are verified against the pinned `catalog/index.json` (size + SHA-256)
before running; the Blood guests are the working-tree builds of the Blood port
repository.

| Label | Binary | Bytes | SHA-256 (first 16) | Declared version |
| --- | --- | ---: | --- | --- |
| `rust-lrclib-0.3.0` | `vehicoule-plugins/catalog/dist/org.vehicoule.lrclib-0.3.0.wasm` | 156,984 | `f83c623e444b29b3` | 0.3.0, wire 1.0 |
| `blood-lrclib-0.3.1` | `vehicoule-plugins-blood/plugins/lrclib/lrclib.wasm` | 414,259 | `11fe8b4603138b28` | 0.3.1, wire 1.0 |
| `rust-ytm-0.4.1` | `vehicoule-plugins/catalog/dist/org.vehicoule.ytm-0.4.1.wasm` | 475,661 | `d57b587a404e45a9` | 0.4.1, wire 1.1 |
| `blood-ytm-0.5.0` | `vehicoule-plugins-blood/plugins/ytm/ytm.wasm` | 1,141,940 | `4365c73a239be32f` | 0.5.0, wire 1.2 |

The Blood ports declare newer versions than the Rust reference (with
intentional fixes: G1/R1 album-retry and multi-artist validation, R2/R4
visitorData discipline, multi-kind search, wire 1.2). This is therefore a
language **and** version comparison, not a same-version one; byte-identical
outputs on the matched operations (below) are the parity evidence.

## Methodology

- **Engine**: wasmi 2.0.4 (`stable, std, validate, auto-dispatch`), default
  `LazyTranslation` compilation, fuel metering on — the same engine family and
  configuration as the reference conformance runner and the production
  candidate host.
- **Host ABI and limits**: the benchmark runner
  (`tools/bench/guests/runner`) implements the same `extism:host/env` ABI,
  exchange matching (first-match-wins, reusable exchanges, 404 on no match)
  and host limits as both conformance runners: 8 MiB module cap, 256 memory
  pages, 16,384 funcref table elements, 250,000,000 fuel per invocation,
  12 host HTTP calls per invocation, 8 MiB live host blocks, 2 MiB per HTTP
  response body. No real network I/O ever occurs; every `http_request` is
  answered from the recorded exchanges.
- **Fixtures**: `conformance/fixtures/{lrclib,ytm}/recorded.json` from the
  pinned reference checkout, verified byte-identical in both plugin checkouts
  before running. They were recorded from the Rust guest's traffic; that both
  guests' requests match the same exchanges is itself a result (request logs
  below).
- **Workload** (`tools/bench/guests/workload.json`): 7 metadata operations —
  per plugin `manifest` (network denied), plus lrclib `lyrics` hit and miss,
  and ytm `search`, `candidates`, `resolve`. Request envelopes mirror the
  reference runner's bytes; optional null fields are omitted only where one
  guest rejects explicit JSON null (ytm `search` `locale`: the Blood parser
  rejects `"locale": null`, the Rust reference accepts it; both accept an
  omitted field, so the matched bytes stay identical for both).
- **Measurement**: one guest per fresh process; 3 process repeats per guest;
  9 calls per operation per process (first = cold, includes lazy compilation
  of reached functions; remaining 8 = warm). Module compile (`Module::new`)
  and instantiation timed separately. Call latency measured around
  `vehicoule_invoke` with `Instant`; fuel consumed = budget − remaining after
  each call. Peak RSS from `/usr/bin/time -l` per process (max across repeats;
  process-wide, includes the runner baseline). Tables report medians across
  repeats; warm min–max shows spread.
- **Validation per call**: exit code 0, JSON envelope shape, expected
  `ok`/error code, required result fields, deep subset match, minimum array
  lengths; warm calls must reproduce the cold call's output bytes
  (determinism check).

## Size

| Guest | Module bytes | vs Rust | Memory pages init/max | Funcref table | Functions | Imports | Compile ms | Instantiate ms | Peak RSS bytes |
| --- | ---: | ---: | --- | --- | ---: | ---: | ---: | ---: | ---: |
| rust-lrclib-0.3.0 | 156,984 | 1.00x | 17 / none | 110/110 | 416 | 16 | 1.451 | 0.036 | 7,897,088 |
| blood-lrclib-0.3.1 | 414,259 | 2.64x | 17 / none | 1/1 | 240 | 14 | 1.621 | 0.041 | 7,847,936 |
| rust-ytm-0.4.1 | 475,661 | 1.00x | 17 / none | 227/227 | 1,123 | 16 | 3.109 | 0.042 | 10,190,848 |
| blood-ytm-0.5.0 | 1,141,940 | 2.40x | 17 / none | 4/4 | 504 | 14 | 6.441 | 0.029 | 12,730,368 |

All modules are far below the 8 MiB host cap (largest is 13.7% of it). Blood
modules are 2.4–2.6x larger but carry fewer functions and a much smaller
function table; ytm compile time is 2.1x. Peak RSS differences are small and
process-wide (the runner baseline dominates); the Blood ytm process peaks
1.25x the Rust ytm process.

## Latency (medians across 3 processes; ms)

| Operation | Rust cold | Blood cold | Rust warm | Blood warm | Warm ratio |
| --- | ---: | ---: | ---: | ---: | ---: |
| lrclib-manifest | 1.658 | 1.898 | 0.012 | 0.019 | 1.58x |
| lrclib-lyrics-hit | 1.433 | 4.691 | 0.329 | 0.824 | 2.50x |
| lrclib-lyrics-miss | 0.407 | 0.902 | 0.056 | 0.069 | 1.23x |
| ytm-manifest | 2.519 | 1.325 | 0.014 | 0.018 | 1.29x |
| ytm-search | 2.784 | 5.760 | 1.449 | 1.420 | 0.98x |
| ytm-candidates | 2.223 | 5.422 | 1.706 | 3.545 | 2.08x |
| ytm-resolve | 1.382 | 2.336 | 0.392 | 0.661 | 1.69x |

Warm warm min–max spread (ms): rust 0.006–4.378, blood 0.009–9.456 across all
operations; the widest single spread is blood ytm-candidates 2.424–9.456.
Cold calls include lazy compilation and are 3–130x the warm median depending
on operation.

## Resource limits

Fuel per invocation is metered against the 250,000,000 budget shared with both
conformance runners. Fuel warm medians (budget share in parentheses):

| Operation | Rust fuel warm | Blood fuel warm | Ratio | Blood share of budget |
| --- | ---: | ---: | ---: | ---: |
| lrclib-manifest | 25,089 | 88,548 | 3.53x | 0.04% |
| lrclib-lyrics-hit | 531,321 | 3,323,783 | 6.26x | 1.33% |
| lrclib-lyrics-miss | 101,381 | 363,360 | 3.58x | 0.15% |
| ytm-manifest | 29,325 | 91,150 | 3.11x | 0.04% |
| ytm-search | 3,368,417 | 11,740,141 | 3.49x | 4.70% |
| ytm-candidates | 3,928,851 | 36,876,652 | 9.39x | 14.75% |
| ytm-resolve | 753,408 | 3,425,097 | 4.55x | 1.37% |

The maximum observed consumption is blood ytm-candidates cold at 37,800,666
fuel (15.1% of budget); the Rust maximum is 4,020,782 (1.6%). No operation
approaches the budget on either guest, but the Blood guests consume 3.1–9.4x
more fuel per call, so the budget headroom is roughly an order of magnitude
smaller for Blood guests.

Other resources per operation (cold call): host HTTP calls are identical
between guests (0 for manifests, 1 for lyrics/search/candidates, 2 for
resolve); host-block high-water is 210–20,693 bytes against the 8 MiB cap;
linear memory stays at 17–18 pages against the 256-page cap (Rust guests grow
17→18 pages on any operation; Blood lrclib stays at 17; Blood ytm grows to 18
on search/candidates/resolve). Output envelopes are 145–4,715 bytes.

## Validation

1. **Per-operation expectations**: all 14 operation-guest combinations passed
   every call in every process (envelope shape, `ok`/error code, required
   fields, subset match, minimum array lengths). Determinism held: every warm
   call reproduced the cold call's output bytes.
2. **Request parity**: both guests of each plugin issued byte-comparable
   request sequences that matched the same recorded exchanges — lrclib lyrics
   hit → exchange #0 (200), miss → 404 → `no_match`; ytm search/candidates →
   search exchange #0; ytm resolve → `sw.js_data` exchange #4 + player
   exchange #5. Manifests made no HTTP requests (network denied) on both.
3. **Cross-guest output comparison** (cold-call envelopes):
   - Byte-identical: lrclib lyrics hit, lrclib lyrics miss, ytm resolve.
   - lrclib manifest: only `result.version` differs ("0.3.0" vs "0.3.1").
   - ytm manifest: `version` 0.4.1 vs 0.5.0, `contractVersion` 1.1 vs 1.2,
     `capabilities` 5 vs 6 (Blood adds `catalog-explore`).
   - ytm search: Rust items carry `editionHints` (optional `SearchItem`
     field), Blood items omit it; `artworkUrl` thumbnail size differs
     (`w1200-h1200` vs `w226-h226`).
   - ytm candidates: `artworkUrl` size differs as above; Blood adds
     `explicit: true` on one candidate. `editionHints` is present in **both**
     candidates outputs — the Blood repo README's known-deviation note about
     `editionHints` is stale for the 0.5.0 guest.
4. **Independent reference-runner phase**: the pinned reference conformance
   runner (`vehicoule-conformance`) was built offline from the archived pin
   and run three ways:
   - Default mode (catalog signature verification + both Rust dist guests,
     `--now 2026-12-24T12:00:00Z`): **32 checks passed across 2 plugins**.
   - `--stage` with blood-lrclib-0.3.1: **8 checks passed** (preflight,
     manifest, wire negotiation, unknown method, lyrics hit, lyrics miss).
   - `--stage` with blood-ytm-0.5.0: **panics at the search check** —
     `ytm search failed: UnsupportedFormat "Invalid search input JSON"`
     (conformance/runner/src/main.rs:796). The reference runner sends
     `"locale": null` in `SearchInput`; the Blood ytm search parser rejects
     explicit JSON null. The candidates and resolve checks passed before it.
     The runner would also fail its later wire-1.2 negotiation check by
     design (Blood ytm 0.5.0 accepts wire 1.2; that check was written for the
     Rust reference's max 1.1).

## Findings

1. Blood guest modules are 2.4–2.6x larger than the Rust reference guests;
   all remain far below the 8 MiB host cap.
2. Blood guests consume 3.1–9.4x more fuel per call (worst: ytm candidates,
   9.4x, 14.75% of the 250M budget warm). Wall-clock warm latency is 1.2–2.5x
   slower on most operations but at parity on ytm search (0.98x).
3. Behavioral parity on the matched metadata operations is exact for lrclib
   lyrics (hit and miss) and ytm resolve — byte-identical envelopes.
4. Divergences found: Blood ytm search rejects explicit `"locale": null`
   (stricter than the Rust reference and than the Blood candidates parser,
   which accepts nulls); Blood ytm omits the optional `editionHints` on
   search items; thumbnail `artworkUrl` size selection differs
   (`w1200` vs `w226`); Blood ytm 0.5.0 emits `explicit: true` where the Rust
   0.4.1 omits it; manifest version/capabilities differ by design (newer
   port).
5. The Blood lrclib 0.3.1 guest passes the full reference conformance runner
   (8/8); the Blood ytm 0.5.0 guest passes its candidates and resolve checks
   but fails the reference runner's search check on the null-locale input.

## Limits and open items

- One host (Apple M5, macOS 27.3); no Android measurement. The production
  `PluginRuntime` host (vehicoule repo) was not exercised — its pinned
  revision is not checked out on this machine, and the C-ABI probe path
  (`probes/providers/measure.sh`) measures a different scope (per-call fresh
  runtime, no fuel metrics).
- wasmi default `LazyTranslation` compilation: cold calls include lazy
  compilation of reached functions; an eager-compilation configuration was
  not measured.
- Fixtures were recorded from the Rust guest's HTTP traffic; operations whose
  request shape no recorded exchange covers were not benchmarked (error-path
  specs under `conformance/fixtures/errors/` are Blood-port-specific and out
  of scope for a matched comparison).
- The Blood guests are newer versions than the Rust reference; a same-version
  language comparison would require building the Rust guests from the Blood
  port's target versions, which this benchmark deliberately did not do (no
  guest rebuilds).
- Peak RSS is process-wide and includes the runner baseline; it does not
  isolate guest-attributable memory. Long-run memory growth, cancellation
  during pure Wasm computation and wall-clock deadlines without HTTP remain
  unmeasured (tracked under D06 in the sibling runtime).
