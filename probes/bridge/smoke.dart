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
        check(favorite(handle, 42, false) == 1, 'favorite removed');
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
