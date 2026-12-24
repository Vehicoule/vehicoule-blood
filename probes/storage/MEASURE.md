# Large storage checkpoint benchmark

`measure.mjs` measures the `large`, `reopen` and `mutate` modes from `main.blood` and `scale.blood`. The fixture contains 10,000 mixed items and 2,500 recording metadata rows and is saved as database v4. The extra catalogues are empty in this scale fixture.

## Run

From the repository root:

```sh
node probes/storage/measure.mjs --runs 5
```

The script can also be invoked by absolute path from another directory. It requires macOS, Node.js, Blood 0.0.19, and `/usr/bin/time -l`.

- The default is 5 runs; `--runs` accepts 1 through 10. Each run uses a new temporary database.
- Each iteration measures a no-argument process (expected exit 2), then `large`, then `reopen` in separate fresh processes. The reopen uses the database just written by `large` and verifies every fixture item. A third process loads the database, clears one favorite and saves the full checkpoint. A fourth verifies the edit.
- The probe is built once with `blood build --release`; the build timeout is 180 seconds. `--timeout-ms` bounds each measured process from 1,000 through 120,000 ms (default 60,000 ms).
- `elapsedMs`, `userMs`, and `systemMs` come from `/usr/bin/time -l`. `wallMs` is measured by Node and includes the `time` wrapper. `peakRssBytes` is the macOS `maximum resident set size` value in bytes.
- `elapsedMinusStartupMs` is the approximate difference between the phase and the separate no-argument startup measurement; it is not an independent phase measurement. RSS is reported for the whole measured process and is not subtracted.
- `dbBytes` is the database file size after save, reopen and mutation. JSON is written to stdout, with diagnostics on stderr. The temporary binary and databases are removed in a `finally` block, including on failure.
- Timeouts are operational bounds, not performance gates. The script defines no performance target or regression threshold.

## Observations

Five release runs per schema on an Apple M5, macOS 27.3 arm64, 16 GiB RAM, Blood 0.0.19, Node 24.22.3. The v3 measurement used the storage code at f0789cf. The v4 run added the mutation case. Wall time includes process startup and the timing wrapper. The coarse system timer sometimes returned zero for a full reopen. Use the high-resolution wall measurements below.

| Schema | Operation | Median wall ms | Wall range ms | Maximum RSS bytes | File bytes |
| --- | --- | ---: | ---: | ---: | ---: |
| v3 | save | 23.14 | 22.535–40.592 | 13549568 | 806912 |
| v3 | reopen | 5.72 | 5.183–7.564 | 10993664 | 806912 |
| v4 | save | 22.34 | 22.176–43.92 | 13975552 | 806912 |
| v4 | reopen | 5.275 | 4.869–7.377 | 11747328 | 806912 |
| v4 | mutate | 25.963 | 23.42–31.008 | 18399232 | 806912 |

The mutation case includes a full load, one in-memory change, outgoing and existing state validation and a transactional rewrite. Keep this work off the frame path. These figures do not isolate the cost of the in-memory favorite action.

## Dense v4 catalogue

Historical baseline before D62. The [dense fixture](catalog_scale.blood) adds 2,500 albums, 100 artists, 7,500 occurrences, 2,500 editions, 1,250 films and 10,000 stream associations. Reopen and post-edit verification check the catalogue in separate processes.

Five release runs on the same M5 produced a 3,231,744-byte database.

| Operation | Median wall ms | Wall range ms | Maximum RSS bytes |
| --- | ---: | ---: | ---: |
| Save | 29.416 | 27.795–55.874 | 39944192 |
| Reopen and verify | 9.171 | 8.799–11.505 | 31768576 |
| Load, edit favorite and rewrite | 41.453 | 40.084–46.327 | 59965440 |

The first startup sample took 217 ms. Subtracting that independent startup yields negative values. Use the raw wall measurements above. Coalesce progress writes off the UI thread and remeasure on devices.

## Dense v5 catalogue

Run `VEHICOULE_DENSE=1 node probes/storage/measure.mjs --runs 5`. The current fixture includes four explicit provider bindings and 10,000 opaque media IDs in addition to the v4 content. Reopen and post-edit checks look up every binding in both directions. The script reads the database version using macOS SQLite after the timed operations.

Five release runs on Apple M5 produced a 3,866,624-byte database. Measurements include process launch.

| Operation | Median wall ms | Wall range ms | Maximum RSS bytes |
| --- | ---: | ---: | ---: |
| Save | 34.117 | 32.880–47.116 | 50,249,728 |
| Reopen and verify | 11.648 | 11.222–14.430 | 36,585,472 |
| Load, edit favorite and rewrite | 47.160 | 45.444–52.195 | 62,537,728 |

### Blood 0.0.21 dense v5 verification (macOS Apple Silicon)

Five release runs per mode on 2026-12-24 on an Apple M5, macOS 27.3 arm64, 16 GiB RAM, Blood `0.0.21 (#6a1e4800, store vintage #84dcf744)`, Apple clang 21.0.0 (`BLOOD_CC=/usr/bin/clang`), Node `v24.22.3`. Measurements include process launch and `/usr/bin/time -l` wrapper overhead.

| Fixture | Operation | Median wall ms | Wall range ms | Maximum RSS bytes | File bytes |
| --- | --- | ---: | ---: | ---: | ---: |
| Dense v5 (`VEHICOULE_DENSE=1`) | Save | 49.881 | 43.786–67.434 | 51,003,392 | 3,866,624 |
| Dense v5 (`VEHICOULE_DENSE=1`) | Reopen and verify | 19.764 | 19.041–20.657 | 37,486,592 | 3,866,624 |
| Dense v5 (`VEHICOULE_DENSE=1`) | Load, edit favorite and rewrite | 71.878 | 69.977–73.415 | 63,438,848 | 3,866,624 |
| Standard v5 (default `measure.mjs`) | Save | 30.527 | 27.139–38.112 | 16,842,752 | 806,912 |
| Standard v5 (default `measure.mjs`) | Reopen and verify | 11.663 | 8.140–12.471 | 12,861,440 | 806,912 |
| Standard v5 (default `measure.mjs`) | Load, edit favorite and rewrite | 35.315 | 30.625–51.483 | 20,594,688 | 806,912 |

## Dense v5 catalogue on Android 14 emulator, arm64

Build with `sh probes/storage/android.sh`, install `probes/storage/.blood/device/storage.apk` and launch `org.vehicoule.storagecheck` in fresh processes. On 2026-12-23, the release-compiled Blood 0.0.20 `cdylib` and debug-signed APK (`5,620,343` bytes, 16 KiB LOAD segment alignment verified) wrote the same `3,866,624`-byte v5 database on Android 14 arm64. Each launch runs a cross-launch persisted v5 check in app-private storage (Launch 1 saves `persisted-dense-v5.db` and checks schema v5; Launches 2 and 3 reopen, verify all 10,000 items and bidirectional provider bindings, mutate favorite 0, verify restored search binding and grant refusal, and reset for the next launch), followed by five timed fresh-DB save/reopen/mutate/verify cycles.

| Launch | JNI load (ms) | Cross-launch persisted v5 | Save median (range ms) | Reopen median (range ms) | Mutate median (range ms) | Verify median (range ms) | Peak RSS (KiB) |
| --- | ---: | --- | --- | --- | --- | --- | ---: |
| 1 (PID 27270) | 0.511 | Saved (`3,866,624` B) | 42.372 (22.988–118.197) | 14.607 (9.983–55.757) | 61.065 (46.081–127.178) | 11.119 (10.962–57.552) | 161,896 |
| 2 (PID 27451) | 5.757 | Reopen 34.879 ms · Mutate 147.363 ms | 24.412 (21.900–71.270) | 11.255 (9.667–35.255) | 55.590 (42.807–72.106) | 11.096 (10.618–19.976) | 162,116 |
| 3 (PID 27577) | 7.218 | Reopen 38.412 ms · Mutate 124.106 ms | 24.245 (23.397–84.041) | 10.456 (9.403–43.681) | 48.715 (44.955–144.251) | 12.480 (11.189–22.946) | 162,556 |

Times use `System.nanoTime` on a worker thread and exclude app startup. Peak RSS uses `getrusage(RUSAGE_SELF)` and includes Android, Java and shared mappings. Cold cross-launch rewrites exceeded 120 ms and warm medians remained around 49–61 ms, confirming that full checkpoint rewrites must stay off the UI thread and be coalesced.

## Limits

The measurements cover Apple Silicon macOS and the Android 14 arm64 emulator with synthetic content. They do not predict physical mobile flash latency or include real media bytes. Recheck on target hardware before setting thresholds.
