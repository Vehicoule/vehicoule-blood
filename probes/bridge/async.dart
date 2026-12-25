import 'dart:async';
import 'dart:ffi';

// Asynchronous bridge feasibility probe driver.
//
// Default mode runs against async.dylib only: a dedicated native owner thread
// (see async.c) processes queued favorite commands across Dart awaits and
// delivers results through a NativeCallable.listener. --cross-thread mode
// additionally opens the generated Blood cdylib to verify that using the
// owner thread's handle from the Dart thread is refused. Every wait is
// bounded and every check is deterministic.

typedef ListenerNative = Void Function(
  Int64 id,
  Int32 result,
  Int32 trap,
  Uint64 tid,
);

const int kCancelled = -100;
const int kEnqNotRunning = -1;
const int kEnqFull = -2;
const int kStopNotRunning = 7;
const Duration kBound = Duration(seconds: 10);

class Result {
  Result(this.value, this.trap, this.tid);

  final int value;
  final int trap;
  final int tid;
}

void check(bool condition, String step) {
  if (!condition) throw StateError('check failed: $step');
}

bool sameOrder(List<int> a, List<int> b) {
  if (a.length != b.length) return false;
  for (var i = 0; i < a.length; i++) {
    if (a[i] != b[i]) return false;
  }
  return true;
}

class Probe {
  Probe(String asyncPath) : lib = DynamicLibrary.open(asyncPath) {
    start = lib
        .lookupFunction<
          Int32 Function(Uint64, Pointer<NativeFunction<ListenerNative>>, Bool),
          int Function(int, Pointer<NativeFunction<ListenerNative>>, bool)
        >('vca_start');
    favorite = lib
        .lookupFunction<Int64 Function(Uint64, Bool), int Function(int, bool)>(
          'vca_favorite',
        );
    stop = lib.lookupFunction<Int32 Function(), int Function()>('vca_stop');
    pendingCount = lib.lookupFunction<Int32 Function(), int Function()>(
      'vca_pending',
    );
    setGate = lib.lookupFunction<Void Function(Bool), void Function(bool)>(
      'vca_set_gate',
    );
    threadSelf = lib.lookupFunction<Uint64 Function(), int Function()>(
      'vca_thread_self',
    );
    ownerThread = lib.lookupFunction<Uint64 Function(), int Function()>(
      'vca_owner_thread',
    );
    debugHandle = lib.lookupFunction<Uint64 Function(), int Function()>(
      'vca_debug_handle',
    );
  }

  final DynamicLibrary lib;
  late final int Function(int, Pointer<NativeFunction<ListenerNative>>, bool)
  start;
  late final int Function(int, bool) favorite;
  late final int Function() stop;
  late final int Function() pendingCount;
  late final void Function(bool) setGate;
  late final int Function() threadSelf;
  late final int Function() ownerThread;
  late final int Function() debugHandle;

  final pending = <int, Completer<Result>>{};
  final arrivals = <int>[];
  var lateCount = 0;
  var enqueued = 0;
  final lateSeen = Completer<void>();
  late final NativeCallable<ListenerNative> listener;
  late Pointer<NativeFunction<ListenerNative>> listenerPtr;

  void onResult(int id, int value, int trap, int tid) {
    arrivals.add(id);
    final completer = pending.remove(id);
    if (completer == null) {
      lateCount += 1;
      if (!lateSeen.isCompleted) lateSeen.complete();
      return;
    }
    completer.complete(Result(value, trap, tid));
  }

  void initListener() {
    listener = NativeCallable<ListenerNative>.listener(onResult);
    listenerPtr = listener.nativeFunction;
  }

  int enqueue(int recording, bool value) {
    final id = favorite(recording, value);
    check(id > 0, 'enqueue recording $recording refused (got $id)');
    pending[id] = Completer<Result>();
    enqueued += 1;
    return id;
  }

  Future<Result> awaitResult(int id) => pending[id]!.future.timeout(
    kBound,
    onTimeout: () => throw StateError('timeout waiting for request $id'),
  );

  void expectResult(Result r, int value, int ownerTid, String step) {
    check(r.value == value, '$step: result ${r.value} != $value');
    check(r.trap == 0, '$step: trap ${r.trap} != 0');
    check(r.tid == ownerTid, '$step: thread ${r.tid} != owner $ownerTid');
  }

  Future<void> runCore() async {
    final dartTid = threadSelf();

    check(start(6, listenerPtr, true) == 4, 'owner reports failed open');
    check(
      stop() == kStopNotRunning && debugHandle() == 0,
      'failed open cleaned up',
    );
    // Scene A: commands are processed on the owner thread across Dart awaits.
    check(start(7, listenerPtr, false) == 0, 'start session 7');
    final ownerTid = ownerThread();
    check(ownerTid != 0, 'owner thread published');
    check(ownerTid != dartTid, 'owner thread differs from the Dart thread');

    final id1 = enqueue(42, true);
    expectResult(await awaitResult(id1), 1, ownerTid, 'favorite 42 on');

    await Future.delayed(const Duration(milliseconds: 20));
    final id2 = enqueue(42, true);
    final id3 = enqueue(43, false);
    final id4 = enqueue(42, false);
    check(id2 > id1 && id3 > id2 && id4 > id3, 'request ids increase');
    final batch = await Future.wait([id2, id3, id4].map(awaitResult));
    expectResult(batch[0], 0, ownerTid, 'duplicate favorite');
    expectResult(batch[1], 0, ownerTid, 'unrelated item');
    expectResult(batch[2], 1, ownerTid, 'favorite 42 off');

    // Scene B: a closed gate parks the owner, so bursts queue deterministically.
    setGate(true);
    final burst1 = [for (var i = 0; i < 16; i++) enqueue(100 + i, true)];
    check(pendingCount() == 16, 'queue holds 16 commands');
    check(favorite(999, true) == kEnqFull, 'queue full is refused');
    check(pendingCount() == 16, 'refused enqueue leaves the queue intact');
    var marked = arrivals.length;
    setGate(false);
    final results1 = await Future.wait(burst1.map(awaitResult)).timeout(kBound);
    for (var i = 0; i < 16; i++) {
      expectResult(results1[i], 1, ownerTid, 'burst 1 command $i');
    }
    check(
      sameOrder(arrivals.sublist(marked), burst1),
      'burst 1 delivered FIFO',
    );

    setGate(true);
    final burst2 = [for (var i = 0; i < 16; i++) enqueue(100 + i, true)];
    check(pendingCount() == 16, 'second burst queued');
    check(favorite(999, true) == kEnqFull, 'second burst full');
    marked = arrivals.length;
    setGate(false);
    final results2 = await Future.wait(burst2.map(awaitResult)).timeout(kBound);
    for (var i = 0; i < 16; i++) {
      expectResult(results2[i], 0, ownerTid, 'burst 2 duplicate $i');
    }
    check(
      sameOrder(arrivals.sublist(marked), burst2),
      'burst 2 delivered FIFO',
    );

    // Scene C: stop drains queued commands as cancelled; late calls are refused.
    setGate(true);
    final idP1 = enqueue(200, true);
    final idP2 = enqueue(201, true);
    check(pendingCount() == 2, 'two commands parked at the gate');
    pending.remove(idP2); // simulate a caller that gave up on this request
    check(stop() == 0, 'stop session 7');
    expectResult(
      await awaitResult(idP1),
      kCancelled,
      ownerTid,
      'drained command',
    );
    await lateSeen.future.timeout(kBound);
    check(lateCount == 1, 'one late result tolerated (got $lateCount)');
    check(favorite(42, true) == kEnqNotRunning, 'late enqueue refused');
    check(stop() == kStopNotRunning, 'double stop refused');
    check(ownerThread() == 0, 'owner thread gone after stop');
    check(pendingCount() == 0, 'queue empty after stop');
    check(debugHandle() == 0, 'handle released after stop');

    // Scene D: a fresh session restarts cleanly; ids never alias late results.
    check(start(8, listenerPtr, false) == 0, 'start session 8');
    final ownerTid2 = ownerThread();
    check(
      ownerTid2 != 0 && ownerTid2 != dartTid,
      'second owner thread distinct',
    );
    final id5 = enqueue(42, true);
    check(id5 > idP2, 'request ids stay monotonic across sessions');
    expectResult(
      await awaitResult(id5),
      1,
      ownerTid2,
      'fresh session favorite',
    );
    check(stop() == 0, 'stop session 8');
  }

  Future<void> runCrossThread(String probePath) async {
    final probe = DynamicLibrary.open(probePath);
    final enter = probe.lookupFunction<Int32 Function(), int Function()>(
      'blood_thread_enter',
    );
    final leave = probe.lookupFunction<Void Function(), void Function()>(
      'blood_thread_leave',
    );
    final trapCode = probe.lookupFunction<Int32 Function(), int Function()>(
      'blood_last_trap_code',
    );
    final vcOpen = probe
        .lookupFunction<Uint64 Function(Uint64), int Function(int)>('vc_open');
    final vcFavorite = probe
        .lookupFunction<
          Int32 Function(Uint64, Uint64, Bool),
          int Function(int, int, bool)
        >('vc_favorite');
    final vcClose = probe
        .lookupFunction<Bool Function(Uint64), bool Function(int)>('vc_close');

    final dartTid = threadSelf();
    check(start(9, listenerPtr, false) == 0, 'start session 9');
    final ownerTid = ownerThread();
    check(ownerTid != 0 && ownerTid != dartTid, 'owner thread distinct');
    final handle = debugHandle();
    check(handle != 0, 'session handle published');

    // (a) A foreign thread can own its own handle and use it synchronously.
    final own = vcOpen(77);
    check(own != 0, 'Dart thread opens its own session');
    check(vcFavorite(own, 42, true) == 1, 'own handle works before enter');

    // (b) The owner thread's handle is refused from the Dart thread, registered
    // or not: the non-trapping borrow answers None, mapped to -1 in lib.blood.
    final refused = vcFavorite(handle, 42, true);
    check(
      refused == -1 && trapCode() == 0,
      'unregistered foreign handle refused (result $refused)',
    );
    check(enter() == 0, 'Dart thread registers with the Blood runtime');
    check(vcFavorite(own, 42, true) == 0, 'own handle survives enter');
    check(vcClose(own) == true, 'own session closes cleanly');
    final cross = vcFavorite(handle, 42, true);
    check(
      cross == -1 && trapCode() == 0,
      'registered foreign handle refused (result $cross)',
    );

    // A Dart continuation can run on a different native thread.
    leave();

    // The refused calls changed nothing: the owner thread still sees a fresh
    // favorite and stays healthy.
    final id = enqueue(42, true);
    expectResult(await awaitResult(id), 1, ownerTid, 'owner thread unaffected');

    // (c) After a clean stop the handle is stale: dropped handles are refused.
    check(stop() == 0, 'stop session 9');
    final stale = vcFavorite(handle, 42, true);
    check(stale == -1, 'stale handle refused after close (got $stale)');
  }
}

Future<void> main(List<String> args) async {
  if (args.length < 2) {
    throw ArgumentError(
      'usage: async.dart ASYNC_DYLIB PROBE_DYLIB [--cross-thread]',
    );
  }
  final crossThread = args.contains('--cross-thread');
  final probe = Probe(args[0]);
  probe.initListener();
  try {
    if (crossThread) {
      await probe.runCrossThread(args[1]);
    } else {
      await probe.runCore();
    }
  } finally {
    // Stop before closing the listener: once vca_stop has joined the owner
    // thread, no listener call can happen anymore. If this stop actually
    // drained a session, give posted results one bounded turn to arrive.
    final stopped = probe.stop() == 0;
    if (stopped) await Future.delayed(const Duration(milliseconds: 100));
    probe.listener.close();
  }
  if (crossThread) {
    print(
      'PASS cross-thread refusal probe: foreign handles refused (registered '
      'or not), own handle usable, stale handle refused after close',
    );
  } else {
    print(
      'PASS async owner-thread probe: ${probe.enqueued} commands over 2 '
      'sessions, FIFO bursts, cancel-on-stop, late-call refusal, restart',
    );
  }
}
