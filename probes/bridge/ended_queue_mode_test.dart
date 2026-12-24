import 'dart:async';
import 'dart:convert';

import 'client.dart';
import 'wire.dart';

// Focused tests for `playback.ended` and the `queue.list` queue modes
// (`includeMode` request flag, optional `shuffle`/`repeat` reply keys). The
// transport is scripted: every command is decoded and each step returns
// canned response lines. Run with: dart probes/bridge/ended_queue_mode_test.dart

Future<void> main() async {
  await _endedOps();
  await _endedValidation();
  await _queueListModeOps();
  await _queueListModeValidation();
  _wireQueueListModeValues();
  print('ended/queue-mode tests passed');
}

/// A fake transport that decodes each command and hands it to [handler],
/// which decides the response lines or the failure.
class FakeTransport {
  FakeTransport(this.handler);

  final Future<List<String>> Function(Map<String, Object?> command) handler;
  final List<Map<String, Object?>> sent = <Map<String, Object?>>[];

  Future<List<String>> exchange(String command) {
    final decoded = jsonDecode(command);
    if (decoded is! Map) throw StateError('command is not an object');
    final map = decoded.cast<String, Object?>();
    sent.add(map);
    return handler(map);
  }
}

/// A host that answers hello and attach immediately on the command's session
/// and delegates every other operation to [onOther].
FakeTransport _scriptedHost(
  Future<List<String>> Function(Map<String, Object?> command) onOther,
) {
  return FakeTransport((command) async {
    final id = command['id'] as String;
    final session = command['session'] as String;
    final op = command['op'] as String;
    if (op == 'hello') {
      return [_result(id, session, 'applied', change: null)];
    }
    if (op == 'attach') {
      return [
        _result(
          id,
          session,
          'applied',
          change: null,
          value: _attachValue(session, '1'),
        ),
      ];
    }
    return onOther(command);
  });
}

String _result(
  String id,
  String session,
  String status, {
  Object? change,
  Object? value,
  String? refusal,
  String? error,
}) {
  final map = <String, Object?>{
    'v': 1,
    'kind': 'result',
    'id': id,
    'session': session,
    'status': status,
  };
  switch (status) {
    case 'applied':
      map['change'] = change;
      if (value != null) map['value'] = value;
    case 'refused':
      map['refusal'] = refusal;
    case 'failed':
      map['error'] = error;
    default:
      throw StateError('unknown status $status');
  }
  return jsonEncode(map);
}

String _eventLine(String session, String seq, Object? change) {
  return jsonEncode(<String, Object?>{
    'v': 1,
    'kind': 'event',
    'session': session,
    'seq': seq,
    'change': change,
  });
}

Map<String, Object?> _attachValue(String session, String generation) {
  return <String, Object?>{
    'client': <String, Object?>{'session': session, 'generation': generation},
    'active': null,
    'playing': null,
    'favorite': false,
  };
}

Map<String, Object?> _playbackChange({
  Object? playing,
  Object? active,
}) {
  return <String, Object?>{
    'kind': 'playback',
    'playing': playing,
    'active': active,
  };
}

Map<String, Object?> _queueListValue({
  Object? shuffle,
  Object? repeat,
  bool withModes = false,
}) {
  return <String, Object?>{
    'entries': <Object?>[
      <String, Object?>{
        'entry': <String, Object?>{'session': '6', 'serial': '1'},
        'track_id': '42',
      },
    ],
    'selected': <String, Object?>{'session': '6', 'serial': '1'},
    'active': null,
    if (withModes) 'shuffle': shuffle,
    if (withModes) 'repeat': repeat,
  };
}

/// `playback.ended` carries the same load args and result conventions as
/// `playback.next`: advanced, ignored no-op, stopped, and `stale_load`.
Future<void> _endedOps() async {
  final events = <BridgeEvent>[];
  var step = 0;
  final transport = _scriptedHost((command) async {
    step += 1;
    final id = command['id'] as String;
    final session = command['session'] as String;
    final op = command['op'] as String;
    final args = command['args'] as Map<String, Object?>;
    if (op == 'playback.ended') {
      _check(
        _sameJson(args, {
          'load': {'session': '6', 'serial': '12'},
        }),
        'playback.ended args shape (step $step)',
      );
    }
    if (step == 1) {
      final change = _playbackChange(
        playing: {'kind': 'track', 'id': '42'},
        active: {
          'load': {'session': '6', 'serial': '13'},
          'position_ms': '0',
        },
      );
      return [
        _result(id, session, 'applied', change: change),
        _eventLine(session, '1', change),
      ];
    }
    if (step == 2) {
      // Ignored end: null change, no event.
      return [_result(id, session, 'applied', change: null)];
    }
    if (step == 3) {
      final change = _playbackChange(playing: null, active: null);
      return [
        _result(id, session, 'applied', change: change),
        _eventLine(session, '2', change),
      ];
    }
    if (step == 4) {
      return [_result(id, session, 'refused', refusal: 'stale_load')];
    }
    throw StateError('unexpected step $step ($op)');
  });
  final client = BridgeClient(transport.exchange, onEvent: events.add);
  await client.connect('6');
  await client.attach();

  final advanced = await client.ended(LoadRef('6', '12'));
  _check(advanced.changed, 'playback.ended advanced changed');
  _check(advanced.playing?.id == '42', 'playback.ended advanced playing');
  _check(
    advanced.active?.load == LoadRef('6', '13'),
    'playback.ended advanced load',
  );
  _check(advanced.active?.positionMs == '0', 'playback.ended advanced position');

  final ignored = await client.ended(LoadRef('6', '12'));
  _check(!ignored.changed, 'playback.ended ignored no-op');
  _check(ignored.playing == null && ignored.active == null, 'ignored fields');

  final stopped = await client.ended(LoadRef('6', '12'));
  _check(stopped.changed, 'playback.ended stopped changed');
  _check(
    stopped.playing == null && stopped.active == null,
    'playback.ended stopped clears playing/active',
  );

  final refused = await _expectThrows<BridgeRefusedException>(
    () => client.ended(LoadRef('6', '12')),
    'stale_load playback.ended',
  );
  _check(refused.refusal == 'stale_load', 'playback.ended stale_load refusal');

  _check(events.length == 2, 'two correlated playback events emitted');
  _check(events[0].change['kind'] == 'playback', 'event 0 playback');
  _check(events[1].change['kind'] == 'playback', 'event 1 playback');
  client.detach();
}

/// Strict validation of `playback.ended` replies and their events.
Future<void> _endedValidation() async {
  Future<BridgeClient> clientReturning(
    Future<List<String>> Function(Map<String, Object?> command) onOther,
  ) async {
    final client = BridgeClient(_scriptedHost(onOther).exchange);
    await client.connect('6');
    await client.attach();
    return client;
  }

  // A playback event that contradicts the reply transition fails the request
  // and suppresses the event.
  final events = <BridgeEvent>[];
  final withEvents = BridgeClient(
    _scriptedHost((command) async {
      final id = command['id'] as String;
      final session = command['session'] as String;
      return [
        _result(id, session, 'applied', change: _playbackChange(
          playing: {'kind': 'track', 'id': '42'},
          active: {
            'load': {'session': '6', 'serial': '13'},
            'position_ms': '0',
          },
        )),
        _eventLine(session, '1', _playbackChange(
          playing: {'kind': 'track', 'id': '99'},
          active: {
            'load': {'session': '6', 'serial': '13'},
            'position_ms': '0',
          },
        )),
      ];
    }).exchange,
    onEvent: events.add,
  );
  await withEvents.connect('6');
  await withEvents.attach();
  await _expectThrows<BridgeProtocolException>(
    () => withEvents.ended(LoadRef('6', '12')),
    'contradicting playback.ended event',
  );
  _check(events.isEmpty, 'contradicting event suppressed');
  withEvents.detach();

  // An active load on a foreign session fails the request.
  final foreignSession = await clientReturning((command) async {
    final id = command['id'] as String;
    final session = command['session'] as String;
    return [
      _result(id, session, 'applied', change: _playbackChange(
        playing: {'kind': 'track', 'id': '42'},
        active: {
          'load': {'session': '7', 'serial': '13'},
          'position_ms': '0',
        },
      )),
    ];
  });
  await _expectThrows<BridgeProtocolException>(
    () => foreignSession.ended(LoadRef('6', '12')),
    'foreign-session playback.ended active load',
  );
  foreignSession.detach();

  // Client-scoped commands require a prior attach.
  final unattached = BridgeClient(_scriptedHost((command) async {
    throw StateError('unexpected op ${command['op']}');
  }).exchange);
  await unattached.connect('6');
  await _expectThrows<StateError>(
    () => unattached.ended(LoadRef('6', '12')),
    'playback.ended before attach',
  );
  unattached.detach();
}

/// `queue.list` sends `includeMode: true` only when enabled and exposes the
/// optional reply modes as nullable fields.
Future<void> _queueListModeOps() async {
  var step = 0;
  final transport = _scriptedHost((command) async {
    step += 1;
    final id = command['id'] as String;
    final session = command['session'] as String;
    final op = command['op'] as String;
    final args = command['args'] as Map<String, Object?>;
    if (op != 'queue.list') throw StateError('unexpected op $op');
    if (step == 1) {
      _check(args.isEmpty, 'queue.list default args stay empty');
      return [
        _result(
          id,
          session,
          'applied',
          change: null,
          value: _queueListValue(),
        ),
      ];
    }
    if (step == 2) {
      _check(
        _sameJson(args, {'includeMode': true}),
        'queue.list includeMode args',
      );
      return [
        _result(
          id,
          session,
          'applied',
          change: null,
          value: _queueListValue(shuffle: true, repeat: 'all', withModes: true),
        ),
      ];
    }
    if (step == 3) {
      _check(
        _sameJson(args, {'includeMode': true}),
        'queue.list includeMode args (old reply)',
      );
      // A host that predates queue modes answers the old shape.
      return [
        _result(
          id,
          session,
          'applied',
          change: null,
          value: _queueListValue(),
        ),
      ];
    }
    if (step == 4) {
      _check(args.isEmpty, 'queue.list includeMode false omits the key');
      return [
        _result(
          id,
          session,
          'applied',
          change: null,
          value: _queueListValue(shuffle: false, repeat: 'one', withModes: true),
        ),
      ];
    }
    throw StateError('unexpected step $step');
  });
  final client = BridgeClient(transport.exchange);
  await client.connect('6');
  await client.attach();

  final plain = await client.queueList();
  _check(plain.entries.length == 1, 'queueList entry count');
  _check(plain.shuffle == null, 'queueList default shuffle null');
  _check(plain.repeat == null, 'queueList default repeat null');

  final withMode = await client.queueList(includeMode: true);
  _check(withMode.shuffle == true, 'queueList includeMode shuffle');
  _check(withMode.repeat == 'all', 'queueList includeMode repeat');
  _check(withMode.selected == LoadRef('6', '1'), 'queueList selected kept');

  final oldReply = await client.queueList(includeMode: true);
  _check(oldReply.shuffle == null, 'old reply shuffle null');
  _check(oldReply.repeat == null, 'old reply repeat null');

  // Even when the reply carries modes, a disabled request omits the key.
  final disabled = await client.queueList(includeMode: false);
  _check(disabled.shuffle == false, 'queueList disabled shuffle parsed');
  _check(disabled.repeat == 'one', 'queueList disabled repeat parsed');
  client.detach();
}

/// Malformed mode keys fail the request before any result is returned.
Future<void> _queueListModeValidation() async {
  Future<BridgeClient> clientReturning(Object? value) async {
    final client = BridgeClient(_scriptedHost((command) async {
      final id = command['id'] as String;
      final session = command['session'] as String;
      return [_result(id, session, 'applied', change: null, value: value)];
    }).exchange);
    await client.connect('6');
    await client.attach();
    return client;
  }

  final badShuffle = await clientReturning(
    _queueListValue(shuffle: 'yes', repeat: 'all', withModes: true),
  );
  await _expectThrows<BridgeProtocolException>(
    () => badShuffle.queueList(includeMode: true),
    'non-boolean queue.list shuffle',
  );
  badShuffle.detach();

  final badRepeat = await clientReturning(
    _queueListValue(shuffle: true, repeat: 'sometimes', withModes: true),
  );
  await _expectThrows<BridgeProtocolException>(
    () => badRepeat.queueList(includeMode: true),
    'unsupported queue.list repeat mode',
  );
  badRepeat.detach();

  final numericRepeat = await clientReturning(
    _queueListValue(shuffle: true, repeat: 5, withModes: true),
  );
  await _expectThrows<BridgeProtocolException>(
    () => numericRepeat.queueList(includeMode: true),
    'non-string queue.list repeat',
  );
  numericRepeat.detach();

  // The result type itself refuses an unsupported repeat mode.
  _expectSyncThrow<ArgumentError>(
    () => QueueListResult(
      entries: const <QueueRow>[],
      selected: null,
      active: null,
      repeat: 'sometimes',
    ),
    'QueueListResult repeat validation',
  );

  final unattached = BridgeClient(_scriptedHost((command) async {
    throw StateError('unexpected op ${command['op']}');
  }).exchange);
  await unattached.connect('6');
  await _expectThrows<StateError>(
    () => unattached.queueList(includeMode: true),
    'queueList before attach',
  );
  unattached.detach();
}

/// The wire decoder accepts the optional mode keys, validates them, and
/// keeps decoding the old queue.list value shape byte-for-byte.
void _wireQueueListModeValues() {
  const head =
      '{"v":1,"kind":"result","id":"7","session":"6","status":"applied","change":null,"value":';

  final oldStyle = decodeReply(
    '${head}{"entries":[{"entry":{"session":"6","serial":"1"},"track_id":"42"}],"selected":{"session":"6","serial":"1"},"active":null}}',
  );
  final oldValue = _object(oldStyle['value']);
  _check(!oldValue.containsKey('shuffle'), 'old value has no shuffle key');
  _check(!oldValue.containsKey('repeat'), 'old value has no repeat key');

  final withModes = decodeReply(
    '${head}{"entries":[],"selected":null,"active":null,"shuffle":true,"repeat":"all"}}',
  );
  final modeValue = _object(withModes['value']);
  _check(modeValue['shuffle'] == true, 'wire shuffle stays a boolean');
  _check(modeValue['repeat'] == 'all', 'wire repeat stays a string');

  _expectSyncThrow<FormatException>(
    () => decodeReply(
      '${head}{"entries":[],"selected":null,"active":null,"shuffle":"yes","repeat":"all"}}',
    ),
    'wire rejects non-boolean shuffle',
  );
  _expectSyncThrow<FormatException>(
    () => decodeReply(
      '${head}{"entries":[],"selected":null,"active":null,"shuffle":false,"repeat":"sometimes"}}',
    ),
    'wire rejects unsupported repeat mode',
  );
  _expectSyncThrow<FormatException>(
    () => decodeReply(
      '${head}{"entries":[],"selected":null,"active":null,"shuffle":false,"repeat":5}}',
    ),
    'wire rejects non-string repeat',
  );
  _expectSyncThrow<FormatException>(
    () => decodeReply(
      '${head}{"entries":[],"selected":null,"active":null,"modes":true}}',
    ),
    'wire rejects unknown queue.list value field',
  );
  _expectSyncThrow<FormatException>(
    () => decodeReply('${head}{"entries":[],"selected":null}}'),
    'wire still requires the active key',
  );
}

Map<String, Object?> _object(Object? value) {
  if (value is! Map) throw StateError('expected an object, got $value');
  return value.cast<String, Object?>();
}

Future<T> _expectThrows<T>(
  Future<Object?> Function() action,
  String label,
) async {
  try {
    await action();
  } catch (error) {
    if (error is T) return error as T;
    throw StateError('$label threw ${error.runtimeType}: $error');
  }
  throw StateError('$label did not throw');
}

void _expectSyncThrow<T>(void Function() action, String label) {
  try {
    action();
  } catch (error) {
    if (error is T) return;
    throw StateError('$label threw ${error.runtimeType}: $error');
  }
  throw StateError('$label did not throw');
}

bool _sameJson(Object? a, Object? b) {
  if (a is Map && b is Map) {
    return a.length == b.length &&
        a.keys.every((k) => b.containsKey(k) && _sameJson(a[k], b[k]));
  }
  if (a is List && b is List) {
    return a.length == b.length &&
        List.generate(a.length, (i) => i).every((i) => _sameJson(a[i], b[i]));
  }
  return a.runtimeType == b.runtimeType && a == b;
}

void _check(bool condition, String label) {
  if (!condition) throw StateError('check failed: $label');
}
