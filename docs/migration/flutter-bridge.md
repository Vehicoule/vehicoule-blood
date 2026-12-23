# Flutter bridge feasibility

Blood 0.0.19 builds a C ABI shared library with a generated header on Apple Silicon. Both probes use the real Application.set_favorite operation. From the repository root, use Blood, the macOS C compiler, Node.js and Dart on PATH. Set DART to the Flutter SDK's Dart executable when needed.

```sh
sh probes/bridge/check.sh
sh probes/bridge/async.sh
```

## Synchronous ownership

The [Dart driver](../../probes/bridge/smoke.dart) runs 100 sessions. It checks favorite changes, repeated commands, unrelated recordings, stale handles and double close. The [exports](../../probes/bridge/lib.blood) return a scalar event or copy a UTF-8 library snapshot into caller-owned memory. A short buffer returns the required byte length without writing. Dart allocates and frees the buffer, checks an end sentinel and parses both populated and empty favorite lists. No Blood reference outlives the call. This full snapshot is a test payload only.

## Asynchronous delivery

Blood handles belong to the thread that opened them. Registering another thread does not transfer ownership. The [native probe](../../probes/bridge/async.c) keeps one session on a dedicated pthread. Dart submits commands and receives scalar events through NativeCallable.listener. Request IDs remain unique across restarts.

The [async driver](../../probes/bridge/async.dart) checks a simulated failed open followed by successful startup, 39 commands over two sessions, ordered delivery, a full 16-command queue, cancellation on stop, abandoned requests, late calls and restart. A separate process checks cross-thread refusal before and after registration. The harness kills a stalled process after 30 seconds. The native join itself waits for the current command to finish.

## What remains

These macOS tests use one caller and the Dart VM. M4 must exercise the actual Flutter shell, Android packaging, asynchronous variable-size responses, reconnect during outstanding work, and shutdown races. Keep the queue gate, failure injection and debug handle private to the probe. Do not freeze these exports as the public application ABI.
