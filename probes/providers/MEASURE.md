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

These observations exclude live network latency, Flutter, playback and Android. These runs leave cancellation latency and long-term memory growth unmeasured. The pinned index expires on 2027-01-21 at 23:10:46 UTC. Refresh the pin when it expires.

## Controls

- MEASURE_PROFILE defaults to release. Use debug to reproduce the host.sh build profile.
- MEASURE_RUNS selects 1–10 processes per cell, default 3.
- MEASURE_ITERATIONS selects 1–64 calls, default 5. One call leaves no subsequent samples.
- MEASURE_TIMEOUT bounds each measured process in seconds, default 120. REPLAY_TIMEOUT bounds the Cargo build.
- MEASURE_VERBOSE=1 prints raw samples and driver logs before cleanup.

## Android 14 emulator, arm64

Build with `sh probes/providers/device.sh` and launch `org.vehicoule.providercheck` in a fresh process. On 2026-12-23, the debug-signed APK with the reusable session and persisted-trust C ABI (`fixture_session_*`) was 9,650,919 bytes. The worker times JNI and Blood library loading separately. The first call includes lazy loading of the Rust adapter. Each timed run opens one `PluginRuntime`, verifies the signed catalogue once, activates LRCLIB and YTM, runs warm repeated lyrics, search, resolution, native YTM deactivation refusal with LRCLIB slot isolation, YTM reactivation and session teardown. After the six timed runs, launch 1 persists trust state into app-private storage (`vc_provider_trust_check`, mode 3); launches 2 and 3 reactivate both guests offline without online verification (mode 4) and verify fail-closed refusal on missing, corrupt and tampered SHA-256 copies (modes 5 and 6).

Three fresh process launches on 2026-12-23 passed all 18 timed runs plus cross-launch persisted trust. Times use System.nanoTime. Peak RSS uses getrusage(RUSAGE_SELF) and includes Android, Java and shared mappings.

| Launch | JNI load (ms) | First scenario (ms) | Median of next five (ms) | Peak RSS (KiB) | Persisted trust step |
| --- | ---: | ---: | ---: | ---: | --- |
| 1 (PID 26119) | 1.141 | 82.979 | 40.570 | 114756 | Installed on disk |
| 2 (PID 26359) | 3.336 | 34.692 | 28.178 | 113976 | Restored offline + 3 refusals OK |
| 3 (PID 26501) | 4.258 | 36.156 | 26.211 | 114120 | Restored offline + 3 refusals OK |

The measurements exclude app startup and network latency. They do not isolate guest memory or predict physical device performance. The macOS driver measures individual operations, so its timings have a different scope.

## One LRCLIB activation on macOS

Run `sh probes/providers/host.sh measure-reuse` for the release Rust suite with the timing test enabled. On Apple M5, macOS 27.3, the first call after activation took 0.727 ms. The next five calls had a median of 0.166 ms and a maximum of 0.174 ms. These are observations from one run, with no production latency target.

Each interval covers the typed invocation on the same runtime with a new, counted transport. The test verifies one recorded exchange per call and identical serialized successes. It excludes activation, fixture parsing, comparison, Blood FFI and network time. The pinned host starts with a warm instance and can return it to the pool after a successful call or domain error. The public API exposes the activation and grant, not individual instance identities. A separate recovery test covers no match, policy denial and subsequent success on the same activation. Offline Blood runs now reuse one runtime per scenario via `fixture_session_*`; `fixture_invoke` and live opt-in runs keep a fresh runtime per call.
