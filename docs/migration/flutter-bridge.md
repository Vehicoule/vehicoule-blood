# Flutter bridge feasibility

On Apple Silicon, Blood 0.0.19 builds a C ABI shared library with a generated header. The [Dart smoke test](../../probes/bridge/smoke.dart) loads it through dart:ffi and exercises the real Application.set_favorite method. Run from the repository root with Blood and Dart on PATH, or set DART to the Flutter SDK's Dart executable.

```sh
sh probes/bridge/check.sh
```

The [exports](../../probes/bridge/lib.blood) return a scalar change result synchronously. The caller owns a session handle and releases it in a finally block. No buffers need freeing. Each of 100 sessions checks changes, duplicate commands, isolation between recordings, invalid or retired handles and double close. Check the runtime trap code separately because a trapped call can also return zero.

## Remaining integration work

Blood hot box handles are thread-pinned. The probe makes no asynchronous suspension between registration and teardown. A Dart isolate alone does not establish native thread affinity. Test a dedicated native owner thread with queued commands before using long-lived handles across Flutter awaits. Verify asynchronous event delivery, pending cancellation, payload allocation and disposal, reconnect and shutdown races on macOS and Android. This experiment supplies no stable ABI or Flutter UI.
