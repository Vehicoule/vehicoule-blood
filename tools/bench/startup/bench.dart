/// Blood SDK startup benchmark worker.
///
/// Runs one measurement iteration in a fresh process against copies of the
/// built SDK artifacts. The parent shell script (run.sh) copies the dylibs to
/// an isolated temporary directory, spawns this worker once per iteration
/// under /usr/bin/time -l, and aggregates wall time and peak RSS across runs.
///
/// Modes:
///   cold     Open a fresh checkpoint (nonexistent path), connect, attach,
///            close. Measures cold open+attach with the default seed queue.
///   seed     Open a fresh checkpoint, connect, attach, enqueue --queue-size
///            tracks via queue.enqueue_many, close. Persists the checkpoint
///            used by the restore mode. Not timed for reporting.
///   restore  Open an existing checkpoint, connect, attach, queue.list,
///            verify the expected queue length, close. Measures restored
///            queue startup.
///
/// Usage:
///   dart bench.dart --owner-lib=PATH --checkpoint=PATH --session=ID \
///       --mode=cold|seed|restore [--queue-size=N] [--expect-queue=N]
///
/// Output: one JSON line on stdout with per-phase timings in milliseconds.
/// Diagnostics go to stderr. Exit code 0 on success, 1 on failure.
library;

import 'dart:convert';
import 'dart:ffi';
import 'dart:io';

import '../../../sdk/vehicoule_blood_sdk.dart';

Never _fail(String message) {
  stderr.writeln('bench: $message');
  exit(1);
}

Map<String, String> _parseArgs(List<String> args) {
  final result = <String, String>{};
  for (final arg in args) {
    if (!arg.startsWith('--')) _fail('unexpected argument: $arg');
    final eq = arg.indexOf('=');
    if (eq < 0) _fail('expected --key=value: $arg');
    result[arg.substring(2, eq)] = arg.substring(eq + 1);
  }
  return result;
}

Future<void> main(List<String> args) async {
  final opts = _parseArgs(args);
  final ownerLibPath = opts['owner-lib'];
  final checkpointPath = opts['checkpoint'];
  final sessionRaw = opts['session'];
  final mode = opts['mode'];
  if (ownerLibPath == null ||
      checkpointPath == null ||
      sessionRaw == null ||
      mode == null) {
    _fail('missing required --owner-lib/--checkpoint/--session/--mode');
  }
  final session = int.tryParse(sessionRaw);
  if (session == null || session <= 0) _fail('invalid --session: $sessionRaw');
  if (mode != 'cold' && mode != 'seed' && mode != 'restore') {
    _fail('invalid --mode: $mode');
  }
  final queueSize = int.tryParse(opts['queue-size'] ?? '50') ?? 50;
  final expectQueue = int.tryParse(opts['expect-queue'] ?? '0') ?? 0;

  if (!File(ownerLibPath).existsSync()) {
    _fail('owner library not found: $ownerLibPath');
  }

  final timings = <String, double>{};
  final totalWatch = Stopwatch()..start();

  void mark(String label, Stopwatch watch) {
    watch.stop();
    timings[label] = watch.elapsedMicroseconds / 1000.0;
  }

  DynamicLibrary lib;
  final openWatch = Stopwatch()..start();
  try {
    lib = DynamicLibrary.open(ownerLibPath);
  } catch (e) {
    _fail('dlopen failed: $e');
  }
  mark('dlopenMs', openWatch);

  WireOwner? owner;
  BridgeClient? client;
  try {
    final ownerWatch = Stopwatch()..start();
    owner = WireOwner(lib, session, checkpoint: checkpointPath);
    mark('ownerStartMs', ownerWatch);

    client = BridgeClient(owner.exchange);

    final connectWatch = Stopwatch()..start();
    await client.connect('$session');
    mark('connectMs', connectWatch);

    final attachWatch = Stopwatch()..start();
    await client.attach();
    mark('attachMs', attachWatch);

    if (mode == 'seed') {
      final trackIds = [for (var i = 0; i < queueSize; i++) '${1000 + i}'];
      final enqueueWatch = Stopwatch()..start();
      // enqueueMany accepts at most 64 ids per call; batch if larger.
      for (var offset = 0; offset < trackIds.length; offset += 64) {
        final end = offset + 64 < trackIds.length
            ? offset + 64
            : trackIds.length;
        await client.enqueueMany(trackIds.sublist(offset, end));
      }
      mark('enqueueMs', enqueueWatch);
    }

    if (mode == 'restore') {
      final listWatch = Stopwatch()..start();
      final result = await client.queueList(includeMode: true);
      mark('queueListMs', listWatch);
      if (expectQueue > 0 && result.entries.length != expectQueue) {
        _fail(
          'queue length mismatch: expected $expectQueue, '
          'got ${result.entries.length}',
        );
      }
      timings['queueEntries'] = result.entries.length.toDouble();
    }

    final closeWatch = Stopwatch()..start();
    await client.close();
    client.detach();
    await owner.close();
    mark('closeMs', closeWatch);
  } catch (e) {
    try {
      await client?.close();
      client?.detach();
      await owner?.close();
    } catch (_) {}
    _fail('$mode failed: $e');
  }

  totalWatch.stop();
  timings['totalInternalMs'] = totalWatch.elapsedMicroseconds / 1000.0;

  stdout.writeln(
    jsonEncode({
      'mode': mode,
      'session': session,
      'checkpointBytes': File(checkpointPath).existsSync()
          ? File(checkpointPath).lengthSync()
          : 0,
      ...timings,
    }),
  );
  exit(0);
}
