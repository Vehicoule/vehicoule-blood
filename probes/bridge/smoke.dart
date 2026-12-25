import 'dart:convert';
import 'dart:ffi';

void main(List<String> args) {
  final lib = DynamicLibrary.open(args.single);
  final enter = lib.lookupFunction<Int32 Function(), int Function()>(
    'blood_thread_enter',
  );
  final leave = lib.lookupFunction<Void Function(), void Function()>(
    'blood_thread_leave',
  );
  final trap = lib.lookupFunction<Int32 Function(), int Function()>(
    'blood_last_trap_code',
  );
  final open = lib.lookupFunction<Uint64 Function(Uint64), int Function(int)>(
    'vc_open',
  );
  final favorite = lib
      .lookupFunction<
        Int32 Function(Uint64, Uint64, Bool),
        int Function(int, int, bool)
      >('vc_favorite');
  final close = lib.lookupFunction<Bool Function(Uint64), bool Function(int)>(
    'vc_close',
  );

  void check(bool valid, String step) {
    final code = trap();
    if (!valid || code != 0) throw StateError('$step (trap $code)');
  }

  final process = DynamicLibrary.process();
  final allocate = process
      .lookupFunction<
        Pointer<Uint8> Function(Size),
        Pointer<Uint8> Function(int)
      >('malloc');
  final release = process
      .lookupFunction<
        Void Function(Pointer<Uint8>),
        void Function(Pointer<Uint8>)
      >('free');
  final snapshot = lib
      .lookupFunction<
        Uint64 Function(Uint64, Pointer<Uint8>, Size),
        int Function(int, Pointer<Uint8>, int)
      >('vc_snapshot');

  int inspect(int handle, int count) {
    final tiny = allocate(1);
    check(tiny != nullptr, 'allocate length probe');
    late final int length;
    try {
      tiny.value = 123;
      length = snapshot(handle, tiny, 1);
      check(length > 1 && tiny.value == 123, 'short buffer unchanged');
    } finally {
      release(tiny);
    }
    final buffer = allocate(length + 1);
    check(buffer != nullptr, 'allocate snapshot');
    try {
      buffer[length] = 77;
      check(snapshot(handle, buffer, length) == length, 'exact size');
      check(buffer[length] == 77, 'end sentinel');
      final data = jsonDecode(utf8.decode(buffer.asTypedList(length)));
      final favorites = data['favorites'] as List;
      check(favorites.length == count, 'favorite count');
      if (count > 0) check(favorites.single['id'] == 42, 'recording identity');
    } finally {
      release(buffer);
    }
    return length;
  }

  final entered = enter();
  if (entered != 0) throw StateError('Blood thread registration failed');
  try {
    var previous = 0;
    for (var session = 1; session <= 100; session++) {
      final handle = open(session);
      check(handle != 0, 'open');
      try {
        check(favorite(previous, 42, true) == -1, 'stale handle');
        check(favorite(handle, 42, true) == 1, 'favorite changed');
        check(favorite(handle, 42, true) == 0, 'duplicate');
        check(favorite(handle, 43, false) == 0, 'unrelated item');
        final populated = inspect(handle, 1);
        check(favorite(handle, 42, false) == 1, 'favorite removed');
        check(inspect(handle, 0) < populated, 'payload size changed');
      } finally {
        check(close(handle), 'close');
      }
      check(!close(handle), 'double close');
      previous = handle;
    }
  } finally {
    leave();
  }
  print('Dart/Blood bridge passed 100 synchronous sessions');
}
