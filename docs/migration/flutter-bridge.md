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

## Variable-size commands

The [Blood exports](../../probes/bridge/payload.blood) hold one pending JSON array per handle. A short read returns its size and preserves both the caller buffer and the response. A successful read consumes it. Run `blood test probes/bridge/payload_tests.blood` for ownership and input boundaries.

The same pthread accepts either scalar or wire commands for a session. The [Dart owner](../../probes/bridge/owner.dart) releases input after enqueue copies it. The native worker allocates an 8192-byte response buffer before mutation. The callback transfers ownership to Dart, which releases the buffer in a finally block. The cap covers the current control replies. Blood rejects larger control replies with -2 before occupying the pending slot. A mutation may already have applied, so refresh the snapshot before retry. Shutdown joins the owner on a helper isolate. Timed-out Dart requests release their completers while the listener remains alive to free outstanding native buffers. A permanently stalled native call still requires process recovery.

The [async driver for payloads](../../probes/bridge/owner_test.dart) runs under `sh probes/bridge/async.sh`. It replays the ten fixtures before simulated playback, then queues reattachment ahead of a stale command, fills the queue, cancels 16 requests and restarts. Playback setup and seek confirmation still use the separate process harness.

## Lifecycle

The [shell coordinator](../../probes/bridge/lifecycle.dart) orders attachment, absolute favorite edits, seeks, position reports and disposal on one queue. On a `stale_client` refusal it reattaches once and compares the authoritative favorite before retrying; for seeks and position reports, it reattaches once on `stale_client` or `stale_load` and retries against the refreshed active load. [Client tests](../../probes/bridge/client_test.dart) and [push stream tests](../../probes/bridge/push_stream_test.dart) verify that `BridgeClient.events` delivers a generation-fenced broadcast stream for both command-returned and host-pushed events, drops retired-generation events across `attach()` and live load replacement (`vc_wire_replace_load`), and supports multiple listeners with clean close. [Controlled tests](../../probes/bridge/lifecycle_test.dart) first reproduce a retired response after an applied write without serialization. They then gate the native queue to exercise write/seek ordering with resume, stale generation retries for both favorite and seek, live load replacement (`vc_wire_replace_load`) with zero leaked events from the prior attachment and automatic `stale_load` reattach recovery, and disposal with pending work. [Durable restart tests](../../probes/bridge/durable_test.dart) verify favorite, seek and D30 save/unsave-while-playing persistence across restarts, rollback of all three mutations on failed saves, and corruption refusal. [Settings tests](../../probes/bridge/settings_test.dart) exercise `vc_wire_set_region`, `vc_wire_set_provider_disabled` and `vc_wire_device_check` across cold SQLite v5 restarts, proving region validation, provider opt-out gating against host declarations (never granting access without host declaration) and rollback on damaged checkpoints. Run them with `sh probes/bridge/async.sh`.

## Android cross-build

On macOS run `sh probes/bridge/android.sh` to compile the Blood library and its pthread owner for arm64 Android API 28. The default NDK 30.0.16248370 matches the reference Flutter Gradle project. Set ANDROID_NDK_HOME to override it. The build checks ELF headers, exported symbols (15 `vc_*` exports plus 5 runtime helpers), generated declarations, owner linkage by soname and 16 KiB segment alignment. Blood 0.0.19 rejected the tested r27 toolchains.

For a debug build supply a fresh output directory, for example `sh probes/bridge/android.sh .blood/bridge-jni`. The resulting `arm64-v8a` directory contains libvehicoule_blood.so and libvehicoule_owner.so. Keep the reference libvehicoule_ffi.so available for existing Rust calls. The owner exposes test hooks and belongs only in debug builds. Staging neither edits the Flutter project nor installs an APK.

## What remains

These macOS tests use one caller and the Dart VM. The [debug runners](flutter-shell.md#verified-debug-applications) exercise Flutter on macOS and Android. [Packaged acceptance](flutter-shell.md#packaged-acceptance) verified Android `AudioTrack` PCM streaming, `AudioManager` focus duck/restore, `MediaSession` controller callbacks confirmed through Blood API v1, seek, live load replacement with automatic `stale_load` reattachment, D30 unsave-while-playing, resume reattachment, shutdown with a pending favorite, cold restart of favorite, saved state and sought position, rollback for favorite, seek and save mutations, and corruption refusal on both hosts. Keep the queue gate, failure injection, load replacement, device-settings and save probe hooks private to the probe. Do not freeze these exports as the public application ABI.
