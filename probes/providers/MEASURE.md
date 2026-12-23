# Signed guest adapter measurements

Run `sh probes/providers/measure.sh` from the repository root on macOS. The script uses the same archived sibling revisions and offline Cargo cache as [host.sh](host.sh). It requires cc, /usr/bin/time and timeout or gtimeout. The temporary C driver loads the adapter directly. The separate [Blood test](host.sh) checks the application path.

## Release observations

Apple M5, macOS 27.3, 16 GiB, adapter at 22e7850. The release dylib was 8,064,528 bytes including public trust materials, two signed guests and recorded responses. An initial ABI self-test checked invalid arguments, short buffers and unrecorded commands. Its first dlopen took 217.221 ms. The next 24 processes used the warmed file cache.

| Operation | Single call in a fresh process (ms) | First of five (ms) | Subsequent calls (ms) | Peak RSS across five-call runs (bytes) |
| --- | ---: | ---: | ---: | ---: |
| Startup and refusal | 0.384 | 0.421 | 0.205 | 4,358,144 |
| LRCLIB lyrics | 3.118 | 3.073 | 2.458 | 10,485,760 |
| YTM search | 6.751 | 6.631 | 6.112 | 12,419,072 |
| YTM resolution | 5.841 | 5.795 | 5.114 | 12,222,464 |

Each cell uses three new processes. Call times are medians measured around fixture_invoke with CLOCK_MONOTONIC, excluding dlopen. Subsequent calls pool iterations two through five. RSS is the maximum reported by /usr/bin/time -l for the timed command including the timeout wrapper. The script separately reports dlopen and driver time from main, excluding pre-main work.

Every invocation creates a runtime and verifies the signed catalogue against the current clock. The startup sample uses an unrecorded command that returns -3 before activation and includes error reporting. Its interpretation depends on this dispatch order. Successful calls activate the guest and replay recorded HTTP. Repeated replies must match byte for byte within a process.

These observations exclude live network latency, Flutter, playback and Android. Warm instance reuse, cancellation latency and long-term memory growth remain unmeasured. The pinned index expires on 2027-01-21 at 23:10:46 UTC. Refresh the pin when it expires.

## Controls

- MEASURE_PROFILE defaults to release. Use debug to reproduce the host.sh build profile.
- MEASURE_RUNS selects 1–10 processes per cell, default 3.
- MEASURE_ITERATIONS selects 1–64 calls, default 5. One call leaves no subsequent samples.
- MEASURE_TIMEOUT bounds each measured process in seconds, default 120. REPLAY_TIMEOUT bounds the Cargo build.
- MEASURE_VERBOSE=1 prints raw samples and driver logs before cleanup.
