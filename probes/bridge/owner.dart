import 'dart:async';
import 'dart:convert';
import 'dart:ffi';

typedef _Listener = Void Function(Int64, Int32, Pointer<Uint8>);

/// One Dart isolate owns a native session. Stop before replacing it.
class WireOwner {
  WireOwner(DynamicLibrary lib, int session, {bool shell = false}) {
    final start = lib
        .lookupFunction<
          Int32 Function(Uint64, Pointer<NativeFunction<_Listener>>),
          int Function(int, Pointer<NativeFunction<_Listener>>)
        >(shell ? 'vca_shell_start' : 'vca_wire_start');
    _send = lib
        .lookupFunction<
          Int64 Function(Pointer<Uint8>, Size),
          int Function(Pointer<Uint8>, int)
        >('vca_wire_send');
    _stop = lib.lookupFunction<Int32 Function(), int Function()>('vca_stop');
    _release = lib
        .lookupFunction<
          Void Function(Pointer<Uint8>),
          void Function(Pointer<Uint8>)
        >('vca_release');
    _listener = NativeCallable<_Listener>.listener(_receive);
    final code = start(session, _listener.nativeFunction);
    if (code != 0) {
      _listener.close();
      throw StateError('Cannot start owner ($code)');
    }
  }

  final _requests = <int, Completer<List<String>>>{};
  final _drained = Completer<void>();
  late final NativeCallable<_Listener> _listener;
  late final int Function(Pointer<Uint8>, int) _send;
  late final void Function(Pointer<Uint8>) _release;
  late final int Function() _stop;
  bool _closed = false;
  static const _timeout = Duration(seconds: 10);
  static final _malloc = DynamicLibrary.process()
      .lookupFunction<
        Pointer<Uint8> Function(Size),
        Pointer<Uint8> Function(int)
      >('malloc');

  Future<List<String>> exchange(String command) {
    if (_closed) throw StateError('Owner closed');
    final bytes = utf8.encode(command);
    if (bytes.isEmpty || bytes.length > 4096)
      throw ArgumentError('Command size');
    final buf = _malloc(bytes.length);
    if (buf == nullptr) throw StateError('Allocation failed');
    try {
      buf.asTypedList(bytes.length).setAll(0, bytes);
      final id = _send(buf, bytes.length);
      if (id <= 0) throw StateError('Enqueue failed ($id)');
      final response = Completer<List<String>>();
      _requests[id] = response;
      return response.future.timeout(_timeout);
    } finally {
      _release(buf);
    }
  }

  void _receive(int id, int size, Pointer<Uint8> data) {
    final reply = _requests.remove(id);
    try {
      if (reply == null) return;
      if (size <= 0 || size > 8192 || data == nullptr) {
        throw StateError('Owner response failed ($size)');
      }
      final values = jsonDecode(utf8.decode(data.asTypedList(size))) as List;
      reply.complete(values.map(jsonEncode).toList());
    } catch (e, stack) {
      reply?.completeError(e, stack);
    } finally {
      if (data != nullptr) _release(data);
      if (_closed && _requests.isEmpty) _finish();
    }
  }

  void _finish() {
    _listener.close();
    _drained.complete();
  }

  Future<void> close() {
    if (!_closed) {
      _closed = true;
      final code = _stop();
      if (code != 0) throw StateError('Stop failed ($code)');
      // The pthread has joined, but listener messages may still be queued.
      if (_requests.isEmpty) _finish();
    }
    return _drained.future.timeout(_timeout);
  }
}
