import 'dart:async';
import 'dart:convert';

import 'client.dart';

// Controlled-transport tests for the reusable v1 client. The fake transport
// decodes every command and lets each test script the response lines, the
// failure, or the delay. Run with: dart probes/bridge/client_test.dart

Future<void> main() async {
  await _happyPath();
  await _favoriteNoOp();
  await _attachSnapshot();
  await _reattach();
  await _concurrentAttachOutOfOrder();
  await _attachRetiredByDetach();
  await _detachDuringAttachCompletion();
  await _reconnectDuringAttachCompletion();
  await _attachValidationBeforeMutation();
  await _favoriteEventsGatedOnResult();
  await _maxU64RoundTrip();
  await _eventBeforeReply();
  await _strictCorrelation();
  await _attachSessionMismatch();
  await _refusalsAndFailures();
  await _transportFailures();
  await _helloErrorRollsBack();
  await _monotonicIdsAcrossReconnect();
  await _reconnectRetiresPending();
  await _detachRetiresPending();
  await _boundedWaits();
  await _connectTimeoutRollsBack();
  await _delayedReplies();
  await _stateErrors();
  await _validation();
  await _seekAndPosition();
  await _seekAndPositionValidation();
  await _reconnectDuringLiveLoadChangeRejectsPreviousEvents();
  await _saveAndPlaybackOps();
  await _saveAndPlaybackValidation();
  await _queueAndSavedPageOps();
  await _queueAndSavedPageValidation();
  await _queueMoveAndModeOps();
  await _playlistOps();
  await _bookmarkAndSettingsOps();
  await _wave6Validation();
  await _sharedIdCounter();
  print('client tests passed');
}

/// A fake transport that decodes each command and hands it to [handler],
/// which decides the response lines, the failure, or the delay.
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

String _errorLine(String session, String code, {String? id}) {
  return jsonEncode(<String, Object?>{
    'v': 1,
    'kind': 'error',
    if (id != null) 'id': id,
    'session': session,
    'error': code,
  });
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

Map<String, Object?> _attachValue(
  String session,
  String generation, {
  Object? active,
  Object? playing,
  bool favorite = false,
}) {
  return <String, Object?>{
    'client': <String, Object?>{'session': session, 'generation': generation},
    'active': active,
    'playing': playing,
    'favorite': favorite,
  };
}

Map<String, Object?> _favoriteChange(String kind, String id) {
  return <String, Object?>{
    'kind': 'favorite',
    'item': <String, Object?>{'kind': kind, 'id': id},
  };
}

Future<void> _happyPath() async {
  final transport = _scriptedHost((command) async {
    final id = command['id'] as String;
    final session = command['session'] as String;
    return [
      _result(id, session, 'applied', change: _favoriteChange('track', '42')),
      _eventLine(session, '1', _favoriteChange('track', '42')),
    ];
  });
  final events = <BridgeEvent>[];
  final client = BridgeClient(transport.exchange, onEvent: events.add);
  await client.connect('6');
  _check(client.isConnected && client.session == '6', 'connected session');
  final snapshot = await client.attach();
  _check(snapshot.session == '6', 'attach session');
  _check(snapshot.generation == '1', 'attach generation');
  _check(client.generation == '1', 'client stores generation');
  _check(
    snapshot.active == null && snapshot.playing == null && !snapshot.favorite,
    'empty snapshot',
  );
  final result = await client.setFavorite(ItemRef('track', '42'), true);
  _check(result.changed && result.item!.id == '42', 'favorite changed');
  _check(events.length == 1, 'one event delivered');
  _check(events.single.seq == '1', 'event seq');
  _check(events.single.change['kind'] == 'favorite', 'event change kind');

  _check(transport.sent.length == 3, 'three commands sent');
  final hello = transport.sent[0];
  _check(hello['v'] == 1 && hello['kind'] == 'command', 'hello envelope');
  _check(
    hello['id'] == '1' && hello['session'] == '6' && hello['op'] == 'hello',
    'hello fields',
  );
  _check(!hello.containsKey('client'), 'hello omits client');
  _check(_sameJson(hello['args'], <String, Object?>{}), 'hello args empty');
  final attach = transport.sent[1];
  _check(
    attach['id'] == '2' &&
        attach['op'] == 'attach' &&
        !attach.containsKey('client'),
    'attach fields',
  );
  final favorite = transport.sent[2];
  _check(
    favorite['id'] == '3' && favorite['op'] == 'favorite.set',
    'favorite fields',
  );
  _check(
    _sameJson(favorite['client'], <String, Object?>{
      'session': '6',
      'generation': '1',
    }),
    'favorite client',
  );
  _check(
    _sameJson(favorite['args'], <String, Object?>{
      'item': <String, Object?>{'kind': 'track', 'id': '42'},
      'value': true,
    }),
    'favorite args',
  );
  client.detach();
  _check(!client.isConnected && client.session == null, 'detached');
}

Future<void> _favoriteNoOp() async {
  final transport = _scriptedHost((command) async {
    final id = command['id'] as String;
    final session = command['session'] as String;
    return [_result(id, session, 'applied', change: null)];
  });
  final client = BridgeClient(transport.exchange);
  await client.connect('6');
  await client.attach();
  final result = await client.setFavorite(ItemRef('track', '42'), true);
  _check(!result.changed && result.item == null, 'no-op favorite');
  client.detach();
}

Future<void> _attachSnapshot() async {
  final transport = FakeTransport((command) async {
    final id = command['id'] as String;
    final session = command['session'] as String;
    if (command['op'] == 'hello') {
      return [_result(id, session, 'applied', change: null)];
    }
    return [
      _result(
        id,
        session,
        'applied',
        change: null,
        value: _attachValue(
          session,
          '3',
          active: <String, Object?>{
            'load': <String, Object?>{'session': session, 'serial': '12'},
            'position_ms': '95000',
          },
          playing: <String, Object?>{'kind': 'track', 'id': '42'},
          favorite: true,
        ),
      ),
    ];
  });
  final client = BridgeClient(transport.exchange);
  await client.connect('6');
  final snapshot = await client.attach();
  _check(snapshot.generation == '3', 'generation 3');
  final active = snapshot.active!;
  _check(
    active.load.session == '6' && active.load.serial == '12',
    'active load',
  );
  _check(active.positionMs == '95000', 'active position');
  _check(
    snapshot.playing!.kind == 'track' && snapshot.playing!.id == '42',
    'playing item',
  );
  _check(snapshot.favorite, 'favorite true');
  client.detach();
}

Future<void> _reattach() async {
  var generation = 0;
  final transport = FakeTransport((command) async {
    final id = command['id'] as String;
    final session = command['session'] as String;
    if (command['op'] == 'hello') {
      return [_result(id, session, 'applied', change: null)];
    }
    generation += 1;
    return [
      _result(
        id,
        session,
        'applied',
        change: null,
        value: _attachValue(session, '$generation'),
      ),
    ];
  });
  final client = BridgeClient(transport.exchange);
  await client.connect('6');
  final first = await client.attach();
  _check(first.generation == '1', 'first generation');
  final second = await client.attach();
  _check(
    second.generation == '2' && client.generation == '2',
    're-attach replaces generation',
  );
  client.detach();
}

Future<void> _concurrentAttachOutOfOrder() async {
  final attachReplies = <String, Completer<List<String>>>{};
  final transport = FakeTransport((command) {
    final id = command['id'] as String;
    final session = command['session'] as String;
    final op = command['op'] as String;
    if (op == 'hello') {
      return Future.value([_result(id, session, 'applied', change: null)]);
    }
    if (op == 'attach') {
      final completer = Completer<List<String>>();
      attachReplies[id] = completer;
      return completer.future;
    }
    return Future.value([_result(id, session, 'applied', change: null)]);
  });
  final client = BridgeClient(transport.exchange);
  await client.connect('6');
  final first = client.attach();
  final second = client.attach();
  _check(
    attachReplies.length == 2 &&
        attachReplies.containsKey('2') &&
        attachReplies.containsKey('3'),
    'two attach commands in flight: ${attachReplies.keys}',
  );
  // The second attach reply arrives first; it alone may store its generation.
  attachReplies['3']!.complete([
    _result('3', '6', 'applied', change: null, value: _attachValue('6', '2')),
  ]);
  final secondSnapshot = await second;
  _check(secondSnapshot.generation == '2', 'second attach generation');
  _check(client.generation == '2', 'client stores the latest generation');
  // The first attach reply arrives late and out of order; it must not
  // overwrite the generation the second attach stored.
  attachReplies['2']!.complete([
    _result('2', '6', 'applied', change: null, value: _attachValue('6', '1')),
  ]);
  await _expectThrows<BridgeRetiredException>(
    () => first,
    'superseded attach retired',
  );
  _check(
    client.generation == '2',
    'out-of-order attach reply leaves generation untouched',
  );
  // Client-scoped commands keep carrying the surviving generation.
  await client.setFavorite(ItemRef('track', '42'), true);
  final favorite = transport.sent.last;
  _check(
    _sameJson(favorite['client'], <String, Object?>{
      'session': '6',
      'generation': '2',
    }),
    'favorite carries the surviving generation',
  );
  client.detach();
}

Future<void> _attachRetiredByDetach() async {
  final firstAttachReply = Completer<List<String>>();
  var attachCount = 0;
  final transport = FakeTransport((command) {
    final id = command['id'] as String;
    final session = command['session'] as String;
    final op = command['op'] as String;
    if (op == 'hello') {
      return Future.value([_result(id, session, 'applied', change: null)]);
    }
    if (op == 'attach') {
      attachCount += 1;
      if (attachCount == 1) return firstAttachReply.future;
      return Future.value([
        _result(
          id,
          session,
          'applied',
          change: null,
          value: _attachValue(session, '1'),
        ),
      ]);
    }
    return Future.value([_result(id, session, 'applied', change: null)]);
  });
  final client = BridgeClient(transport.exchange);
  await client.connect('6');
  final pending = client.attach();
  final retiredFuture = _expectThrows<BridgeRetiredException>(
    () => pending,
    'attach retired by detach while in flight',
  );
  client.detach();
  final retired = await retiredFuture;
  _check(retired.message.contains('detached'), 'detach reason');
  _check(!client.isConnected && client.generation == null, 'detach state');
  // The late attach reply is dropped and cannot resurrect the generation.
  firstAttachReply.complete([
    _result('2', '6', 'applied', change: null, value: _attachValue('6', '1')),
  ]);
  await Future<void>.delayed(Duration.zero);
  await Future<void>.delayed(Duration.zero);
  _check(
    !client.isConnected && client.generation == null,
    'late attach reply dropped',
  );
  // The client recovers on a fresh session.
  await client.connect('8');
  final snapshot = await client.attach();
  _check(
    snapshot.session == '8' && client.generation == '1',
    'attach after re-connect',
  );
  client.detach();
}

Future<void> _detachDuringAttachCompletion() async {
  var attachCount = 0;
  final transport = FakeTransport((command) {
    final id = command['id'] as String;
    final session = command['session'] as String;
    final op = command['op'] as String;
    if (op == 'hello') {
      return Future.value([_result(id, session, 'applied', change: null)]);
    }
    if (op == 'attach') {
      attachCount += 1;
      final result = _result(
        id,
        session,
        'applied',
        change: null,
        value: _attachValue(session, '1'),
      );
      if (attachCount == 1) {
        // An event arrives with the attach reply; the handler detaches while
        // the reply is being applied, before attach() can store the generation.
        return Future.value([
          _eventLine(session, '1', _favoriteChange('track', '42')),
          result,
        ]);
      }
      return Future.value([result]);
    }
    return Future.value([_result(id, session, 'applied', change: null)]);
  });
  late BridgeClient client;
  var detachOnce = true;
  client = BridgeClient(transport.exchange, onEvent: (event) {
    if (detachOnce) {
      detachOnce = false;
      client.detach();
    }
  });
  await client.connect('6');
  await _expectThrows<BridgeRetiredException>(
    () => client.attach(),
    'attach retired by detach during completion',
  );
  _check(
    !client.isConnected && client.generation == null,
    'detach wins the completion race',
  );
  client.detach();
}

Future<void> _reconnectDuringAttachCompletion() async {
  var attachCount = 0;
  final transport = FakeTransport((command) {
    final id = command['id'] as String;
    final session = command['session'] as String;
    final op = command['op'] as String;
    if (op == 'hello') {
      return Future.value([_result(id, session, 'applied', change: null)]);
    }
    if (op == 'attach') {
      attachCount += 1;
      final result = _result(
        id,
        session,
        'applied',
        change: null,
        value: _attachValue(session, '1'),
      );
      if (attachCount == 1) {
        return Future.value([
          _eventLine(session, '1', _favoriteChange('track', '42')),
          result,
        ]);
      }
      return Future.value([result]);
    }
    return Future.value([_result(id, session, 'applied', change: null)]);
  });
  late BridgeClient client;
  late Future<void> reconnecting;
  var reconnectOnce = true;
  client = BridgeClient(transport.exchange, onEvent: (event) {
    if (reconnectOnce) {
      reconnectOnce = false;
      reconnecting = client.reconnect('7');
    }
  });
  await client.connect('6');
  await _expectThrows<BridgeRetiredException>(
    () => client.attach(),
    'attach retired by reconnect during completion',
  );
  await reconnecting;
  _check(
    client.session == '7' && client.generation == null,
    'reconnect wins the completion race',
  );
  final snapshot = await client.attach();
  _check(
    snapshot.session == '7' && client.generation == '1',
    'attach on the new session',
  );
  client.detach();
}

Future<void> _attachValidationBeforeMutation() async {
  final transport = FakeTransport((command) {
    final id = command['id'] as String;
    final session = command['session'] as String;
    final op = command['op'] as String;
    if (op == 'hello') {
      return Future.value([_result(id, session, 'applied', change: null)]);
    }
    if (op == 'attach') {
      // The active load carries another session: valid on the wire, but the
      // snapshot must be rejected before the generation mutates.
      return Future.value([
        _result(
          id,
          session,
          'applied',
          change: null,
          value: _attachValue(
            session,
            '9',
            active: <String, Object?>{
              'load': <String, Object?>{'session': '7', 'serial': '12'},
              'position_ms': '95000',
            },
          ),
        ),
      ]);
    }
    return Future.value([_result(id, session, 'applied', change: null)]);
  });
  final client = BridgeClient(transport.exchange);
  await client.connect('6');
  await _expectThrows<BridgeProtocolException>(
    () => client.attach(),
    'attach active load session mismatch',
  );
  _check(client.generation == null, 'rejected attach leaves generation unset');
  await _expectThrows<StateError>(
    () => client.setFavorite(ItemRef('track', '42'), true),
    'favorite still requires a successful attach',
  );
  client.detach();
}

Future<void> _favoriteEventsGatedOnResult() async {
  // A mismatched reply change suppresses the event arriving with it.
  {
    final transport = _scriptedHost((command) async {
      final id = command['id'] as String;
      final session = command['session'] as String;
      return [
        _result(id, session, 'applied', change: _favoriteChange('track', '43')),
        _eventLine(session, '1', _favoriteChange('track', '43')),
      ];
    });
    final events = <BridgeEvent>[];
    final client = BridgeClient(transport.exchange, onEvent: events.add);
    await client.connect('6');
    await client.attach();
    await _expectThrows<BridgeProtocolException>(
      () => client.setFavorite(ItemRef('track', '42'), true),
      'mismatched favorite reply change',
    );
    _check(events.isEmpty, 'mismatched reply emits no event');
    client.detach();
  }
  // A favorite event for another item is rejected even when the reply matches.
  {
    final transport = _scriptedHost((command) async {
      final id = command['id'] as String;
      final session = command['session'] as String;
      return [
        _result(id, session, 'applied', change: _favoriteChange('track', '42')),
        _eventLine(session, '1', _favoriteChange('track', '99')),
      ];
    });
    final events = <BridgeEvent>[];
    final client = BridgeClient(transport.exchange, onEvent: events.add);
    await client.connect('6');
    await client.attach();
    await _expectThrows<BridgeProtocolException>(
      () => client.setFavorite(ItemRef('track', '42'), true),
      'mismatched favorite event',
    );
    _check(events.isEmpty, 'mismatched favorite event not emitted');
    client.detach();
  }
  // A refused result suppresses the events arriving with it.
  {
    final transport = _scriptedHost((command) async {
      final id = command['id'] as String;
      final session = command['session'] as String;
      return [
        _result(id, session, 'refused', refusal: 'stale_client'),
        _eventLine(session, '1', _favoriteChange('track', '42')),
      ];
    });
    final events = <BridgeEvent>[];
    final client = BridgeClient(transport.exchange, onEvent: events.add);
    await client.connect('6');
    await client.attach();
    await _expectThrows<BridgeRefusedException>(
      () => client.setFavorite(ItemRef('track', '42'), true),
      'refused favorite result',
    );
    _check(events.isEmpty, 'refused result emits no event');
    client.detach();
  }
  // A malformed favorite event line fails the request before any emission.
  {
    final transport = _scriptedHost((command) async {
      final id = command['id'] as String;
      final session = command['session'] as String;
      return [
        _result(id, session, 'applied', change: _favoriteChange('track', '42')),
        jsonEncode(<String, Object?>{
          'v': 1,
          'kind': 'event',
          'session': session,
          'seq': '1',
          'change': <String, Object?>{
            'kind': 'favorite',
            'item': <String, Object?>{'kind': 'track', 'id': '01'},
          },
        }),
      ];
    });
    final events = <BridgeEvent>[];
    final client = BridgeClient(transport.exchange, onEvent: events.add);
    await client.connect('6');
    await client.attach();
    await _expectThrows<BridgeProtocolException>(
      () => client.setFavorite(ItemRef('track', '42'), true),
      'malformed favorite event',
    );
    _check(events.isEmpty, 'malformed favorite event not emitted');
    client.detach();
  }
  // A valid exchange still emits exactly one matching event.
  {
    final transport = _scriptedHost((command) async {
      final id = command['id'] as String;
      final session = command['session'] as String;
      return [
        _result(id, session, 'applied', change: _favoriteChange('track', '42')),
        _eventLine(session, '1', _favoriteChange('track', '42')),
      ];
    });
    final events = <BridgeEvent>[];
    final client = BridgeClient(transport.exchange, onEvent: events.add);
    await client.connect('6');
    await client.attach();
    final result = await client.setFavorite(ItemRef('track', '42'), true);
    _check(result.changed && result.item!.id == '42', 'valid favorite applied');
    _check(
      events.length == 1 && events.single.seq == '1',
      'valid event emitted once',
    );
    client.detach();
  }
}

Future<void> _maxU64RoundTrip() async {
  const max = '18446744073709551615';
  final transport = FakeTransport((command) async {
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
    final args = (command['args'] as Map).cast<String, Object?>();
    final item = (args['item'] as Map).cast<String, Object?>();
    return [
      _result(id, session, 'applied', change: _favoriteChange(
        item['kind'] as String,
        item['id'] as String,
      )),
    ];
  });
  final client = BridgeClient(transport.exchange);
  await client.connect(max);
  await client.attach();
  final result = await client.setFavorite(ItemRef('track', max), true);
  _check(result.changed && result.item!.id == max, 'max u64 round trip');
  client.detach();
}

Future<void> _eventBeforeReply() async {
  final transport = _scriptedHost((command) async {
    final id = command['id'] as String;
    final session = command['session'] as String;
    return [
      _eventLine(session, '1', _favoriteChange('track', '42')),
      _result(id, session, 'applied', change: _favoriteChange('track', '42')),
    ];
  });
  final events = <BridgeEvent>[];
  final client = BridgeClient(transport.exchange, onEvent: events.add);
  await client.connect('6');
  await client.attach();
  final result = await client.setFavorite(ItemRef('track', '42'), true);
  _check(result.changed, 'reply after event still correlates');
  _check(events.length == 1, 'event delivered');
  client.detach();
}

Future<void> _expectProtocolFailure(
  String label,
  List<String> Function(Map<String, Object?> command) badLines,
) async {
  final transport = _scriptedHost((command) async => badLines(command));
  final client = BridgeClient(transport.exchange);
  await client.connect('6');
  await client.attach();
  await _expectThrows<BridgeProtocolException>(
    () => client.setFavorite(ItemRef('track', '42'), true),
    label,
  );
  client.detach();
}

Future<void> _strictCorrelation() async {
  await _expectProtocolFailure('wrong reply session', (command) => [
    _result(command['id'] as String, '7', 'applied', change: null),
  ]);
  await _expectProtocolFailure('wrong reply id', (command) => [
    _result('99', command['session'] as String, 'applied', change: null),
  ]);
  await _expectProtocolFailure('error without reply id', (command) => [
    _errorLine(command['session'] as String, 'malformed'),
  ]);
  await _expectProtocolFailure('two replies', (command) => [
    _result(
      command['id'] as String,
      command['session'] as String,
      'applied',
      change: null,
    ),
    _result(
      command['id'] as String,
      command['session'] as String,
      'applied',
      change: null,
    ),
  ]);
  await _expectProtocolFailure('missing reply', (command) => [
    _eventLine(
      command['session'] as String,
      '1',
      _favoriteChange('track', '42'),
    ),
  ]);
  await _expectProtocolFailure('malformed line', (command) => ['{']);
  await _expectProtocolFailure('wrong event session', (command) => [
    _result(
      command['id'] as String,
      command['session'] as String,
      'applied',
      change: null,
    ),
    _eventLine('7', '1', _favoriteChange('track', '42')),
  ]);
  await _expectProtocolFailure('event seq repeated in one reply', (command) => [
    _result(
      command['id'] as String,
      command['session'] as String,
      'applied',
      change: null,
    ),
    _eventLine(
      command['session'] as String,
      '1',
      _favoriteChange('track', '42'),
    ),
    _eventLine(
      command['session'] as String,
      '1',
      _favoriteChange('track', '42'),
    ),
  ]);
  await _expectProtocolFailure('changed item mismatch', (command) => [
    _result(
      command['id'] as String,
      command['session'] as String,
      'applied',
      change: _favoriteChange('track', '43'),
    ),
  ]);
  await _expectProtocolFailure('unexpected change kind', (command) => [
    _result(
      command['id'] as String,
      command['session'] as String,
      'applied',
      change: <String, Object?>{
        'kind': 'position',
        'load': <String, Object?>{'session': '6', 'serial': '12'},
      },
    ),
  ]);

  // Event sequence must keep increasing across requests of one connection.
  final transport = _scriptedHost((command) async {
    final id = command['id'] as String;
    final session = command['session'] as String;
    return [
      _result(id, session, 'applied', change: null),
      _eventLine(session, '1', _favoriteChange('track', '42')),
    ];
  });
  final client = BridgeClient(transport.exchange);
  await client.connect('6');
  await client.attach();
  await client.setFavorite(ItemRef('track', '42'), true);
  await _expectThrows<BridgeProtocolException>(
    () => client.setFavorite(ItemRef('track', '42'), false),
    'event seq repeated across requests',
  );
  client.detach();
}

Future<void> _attachSessionMismatch() async {
  final transport = FakeTransport((command) async {
    final id = command['id'] as String;
    final session = command['session'] as String;
    if (command['op'] == 'hello') {
      return [_result(id, session, 'applied', change: null)];
    }
    return [
      _result(
        id,
        session,
        'applied',
        change: null,
        value: _attachValue('7', '1'),
      ),
    ];
  });
  final client = BridgeClient(transport.exchange);
  await client.connect('6');
  await _expectThrows<BridgeProtocolException>(
    () => client.attach(),
    'attach client session mismatch',
  );
  _check(
    client.generation == null,
    'mismatched attach leaves generation unset',
  );
  client.detach();
}

Future<void> _refusalsAndFailures() async {
  final refusedTransport = _scriptedHost((command) async => [
    _result(
      command['id'] as String,
      command['session'] as String,
      'refused',
      refusal: 'stale_client',
    ),
  ]);
  final refusedClient = BridgeClient(refusedTransport.exchange);
  await refusedClient.connect('6');
  await refusedClient.attach();
  final refusal = await _expectThrows<BridgeRefusedException>(
    () => refusedClient.setFavorite(ItemRef('track', '42'), true),
    'stale_client refusal',
  );
  _check(refusal.refusal == 'stale_client', 'refusal code');
  refusedClient.detach();

  final failedTransport = _scriptedHost((command) async => [
    _result(
      command['id'] as String,
      command['session'] as String,
      'failed',
      error: 'not_running',
    ),
  ]);
  final failedClient = BridgeClient(failedTransport.exchange);
  await failedClient.connect('6');
  await failedClient.attach();
  final failed = await _expectThrows<BridgeFailedException>(
    () => failedClient.setFavorite(ItemRef('track', '42'), true),
    'failed status',
  );
  _check(failed.code == 'not_running', 'failed code');
  failedClient.detach();

  final errorTransport = _scriptedHost((command) async => [
    _errorLine(
      command['session'] as String,
      'unknown_op',
      id: command['id'] as String,
    ),
  ]);
  final errorClient = BridgeClient(errorTransport.exchange);
  await errorClient.connect('6');
  await errorClient.attach();
  final protocolError = await _expectThrows<BridgeErrorException>(
    () => errorClient.setFavorite(ItemRef('track', '42'), true),
    'error envelope',
  );
  _check(protocolError.code == 'unknown_op', 'error code');
  _check(protocolError.id == '3', 'error id');
  errorClient.detach();
}

Future<void> _transportFailures() async {
  final asyncTransport = _scriptedHost(
    (command) => Future<List<String>>.error(StateError('link down')),
  );
  final asyncClient = BridgeClient(asyncTransport.exchange);
  await asyncClient.connect('6');
  await asyncClient.attach();
  final asyncError = await _expectThrows<BridgeTransportException>(
    () => asyncClient.setFavorite(ItemRef('track', '42'), true),
    'async transport failure',
  );
  _check(asyncError.cause is StateError, 'transport cause preserved');
  asyncClient.detach();

  final syncTransport = FakeTransport(
    (command) => throw StateError('link down'),
  );
  final syncClient = BridgeClient(syncTransport.exchange);
  await _expectThrows<BridgeTransportException>(
    () => syncClient.connect('6'),
    'sync transport failure',
  );
  _check(!syncClient.isConnected, 'failed connect rolls back');
  syncClient.detach();
}

Future<void> _helloErrorRollsBack() async {
  final transport = FakeTransport((command) async {
    final id = command['id'] as String;
    final session = command['session'] as String;
    return [_errorLine(session, 'unsupported_version', id: id)];
  });
  final client = BridgeClient(transport.exchange);
  final error = await _expectThrows<BridgeErrorException>(
    () => client.connect('6'),
    'hello error',
  );
  _check(error.code == 'unsupported_version', 'hello error code');
  _check(error.id == '1', 'hello error id');
  _check(!client.isConnected && client.session == null, 'hello rolls back');
  client.detach();
}

Future<void> _monotonicIdsAcrossReconnect() async {
  final transport = _scriptedHost((command) async {
    final id = command['id'] as String;
    final session = command['session'] as String;
    return [_result(id, session, 'applied', change: null)];
  });
  final client = BridgeClient(transport.exchange);
  await client.connect('6');
  await client.attach();
  await client.setFavorite(ItemRef('track', '42'), true);
  await client.reconnect('7');
  _check(client.session == '7', 'reconnected session');
  _check(client.generation == null, 'generation cleared by reconnect');
  await _expectThrows<StateError>(
    () => client.setFavorite(ItemRef('track', '42'), true),
    'favorite before re-attach',
  );
  await client.attach();
  await client.setFavorite(ItemRef('track', '42'), true);
  final ids = transport.sent.map((command) => command['id']).toList();
  _check(
    _sameJson(ids, <Object?>['1', '2', '3', '4', '5', '6']),
    'monotonic ids across reconnect: $ids',
  );
  _check(transport.sent[3]['session'] == '7', 'hello on new session');
  client.detach();
}

Future<void> _reconnectRetiresPending() async {
  final favoriteArrived = Completer<void>();
  final lateReply = Completer<List<String>>();
  var favoriteCount = 0;
  final transport = FakeTransport((command) async {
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
    favoriteCount += 1;
    if (favoriteCount == 1) {
      favoriteArrived.complete();
      return lateReply.future;
    }
    return [_result(id, session, 'applied', change: null)];
  });
  final events = <BridgeEvent>[];
  final client = BridgeClient(transport.exchange, onEvent: events.add);
  await client.connect('6');
  await client.attach();
  final pending = client.setFavorite(ItemRef('track', '42'), true);
  final retiredFuture = _expectThrows<BridgeRetiredException>(
    () => pending,
    'pending favorite retired by reconnect',
  );
  await favoriteArrived.future;
  await client.reconnect('7');
  final retired = await retiredFuture;
  _check(retired.message.contains('reconnected'), 'retired reason');

  // The late reply for the retired request is dropped silently.
  lateReply.complete([
    _result('3', '6', 'applied', change: _favoriteChange('track', '42')),
    _eventLine('6', '1', _favoriteChange('track', '42')),
  ]);
  await Future<void>.delayed(Duration.zero);
  await Future<void>.delayed(Duration.zero);
  _check(events.isEmpty, 'late event dropped');

  // The client keeps working on the new session with increasing ids.
  await client.attach();
  final result = await client.setFavorite(ItemRef('track', '42'), true);
  _check(!result.changed, 'post-reconnect favorite');
  final ids = transport.sent.map((command) => command['id']).toList();
  _check(
    _sameJson(ids, <Object?>['1', '2', '3', '4', '5', '6']),
    'ids keep increasing: $ids',
  );
  client.detach();
}

Future<void> _detachRetiresPending() async {
  final favoriteArrived = Completer<void>();
  final lateReply = Completer<List<String>>();
  var favoriteCount = 0;
  final transport = FakeTransport((command) async {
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
    favoriteCount += 1;
    if (favoriteCount == 1) {
      favoriteArrived.complete();
      return lateReply.future;
    }
    return [_result(id, session, 'applied', change: null)];
  });
  final client = BridgeClient(transport.exchange);
  await client.connect('6');
  await client.attach();
  final pending = client.setFavorite(ItemRef('track', '42'), true);
  final retiredFuture = _expectThrows<BridgeRetiredException>(
    () => pending,
    'pending favorite retired by detach',
  );
  await favoriteArrived.future;
  client.detach();
  final retired = await retiredFuture;
  _check(retired.message.contains('detached'), 'detach reason');
  _check(!client.isConnected && client.generation == null, 'detached state');

  lateReply.complete([
    _result('3', '6', 'applied', change: _favoriteChange('track', '42')),
  ]);
  await Future<void>.delayed(Duration.zero);
  await Future<void>.delayed(Duration.zero);

  await _expectThrows<StateError>(() => client.attach(), 'attach while detached');
  await _expectThrows<StateError>(
    () => client.setFavorite(ItemRef('track', '42'), true),
    'favorite while detached',
  );

  // A fresh connect works and ids keep increasing.
  await client.connect('8');
  await client.attach();
  await client.setFavorite(ItemRef('track', '42'), true);
  final ids = transport.sent.map((command) => command['id']).toList();
  _check(
    _sameJson(ids, <Object?>['1', '2', '3', '4', '5', '6']),
    'ids after re-connect: $ids',
  );
  client.detach();
  client.detach();
}

Future<void> _boundedWaits() async {
  final firstReply = Completer<List<String>>();
  var favoriteCount = 0;
  final transport = FakeTransport((command) async {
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
    favoriteCount += 1;
    if (favoriteCount == 1) return firstReply.future;
    return [_result(id, session, 'applied', change: null)];
  });
  final client = BridgeClient(
    transport.exchange,
    timeout: const Duration(milliseconds: 100),
  );
  await client.connect('6');
  await client.attach();
  final stopwatch = Stopwatch()..start();
  final pending = client.setFavorite(ItemRef('track', '42'), true);
  final timeoutFuture = _expectThrows<TimeoutException>(
    () => pending,
    'bounded wait',
  );
  await timeoutFuture;
  stopwatch.stop();
  _check(
    stopwatch.elapsed < const Duration(seconds: 5),
    'wait stayed bounded (${stopwatch.elapsed})',
  );

  // Late lines for the timed-out request are dropped.
  firstReply.complete([
    _result('3', '6', 'applied', change: _favoriteChange('track', '42')),
  ]);
  await Future<void>.delayed(Duration.zero);
  await Future<void>.delayed(Duration.zero);

  final result = await client.setFavorite(ItemRef('track', '42'), false);
  _check(!result.changed, 'request after timeout');
  final ids = transport.sent.map((command) => command['id']).toList();
  _check(
    _sameJson(ids, <Object?>['1', '2', '3', '4']),
    'ids after timeout: $ids',
  );
  client.detach();
}

Future<void> _connectTimeoutRollsBack() async {
  final transport = FakeTransport(
    (command) => Completer<List<String>>().future,
  );
  final client = BridgeClient(
    transport.exchange,
    timeout: const Duration(milliseconds: 100),
  );
  await _expectThrows<TimeoutException>(
    () => client.connect('6'),
    'hello timeout',
  );
  _check(!client.isConnected && client.session == null, 'timeout rolls back');
  client.detach();
}

Future<void> _delayedReplies() async {
  final transport = _scriptedHost((command) async {
    final id = command['id'] as String;
    final session = command['session'] as String;
    await Future<void>.delayed(const Duration(milliseconds: 20));
    return [
      _result(id, session, 'applied', change: _favoriteChange('track', '42')),
      _eventLine(session, '1', _favoriteChange('track', '42')),
    ];
  });
  final events = <BridgeEvent>[];
  final client = BridgeClient(
    transport.exchange,
    timeout: const Duration(seconds: 5),
    onEvent: events.add,
  );
  await client.connect('6');
  await client.attach();
  final result = await client.setFavorite(ItemRef('track', '42'), true);
  _check(result.changed, 'delayed reply applied');
  _check(
    events.length == 1 && events.single.seq == '1',
    'delayed event delivered',
  );
  client.detach();
}

Future<void> _stateErrors() async {
  final transport = _scriptedHost((command) async {
    final id = command['id'] as String;
    final session = command['session'] as String;
    return [_result(id, session, 'applied', change: null)];
  });
  final client = BridgeClient(transport.exchange);
  await _expectThrows<StateError>(() => client.attach(), 'attach while detached');
  await _expectThrows<StateError>(
    () => client.setFavorite(ItemRef('track', '42'), true),
    'favorite while detached',
  );
  await client.connect('6');
  await _expectThrows<StateError>(() => client.connect('6'), 'double connect');
  await _expectThrows<StateError>(
    () => client.setFavorite(ItemRef('track', '42'), true),
    'favorite before attach',
  );
  await client.attach();
  client.detach();
  await _expectThrows<StateError>(() => client.attach(), 'attach after detach');
  client.detach();
  _check(
    transport.sent.length == 2,
    'local failures send nothing: ${transport.sent.length}',
  );
}

Future<void> _validation() async {
  final transport = _scriptedHost((command) async => <String>[]);
  final client = BridgeClient(transport.exchange);
  for (final bad in <String>[
    '',
    '01',
    ' 1',
    '1 ',
    'abc',
    '1.0',
    '18446744073709551616',
    '99999999999999999999999',
  ]) {
    await _expectThrows<ArgumentError>(() => client.connect(bad), 'session "$bad"');
  }
  _check(transport.sent.isEmpty, 'invalid sessions send nothing');
  _expectSyncThrow<ArgumentError>(
    () => BridgeClient(transport.exchange, timeout: Duration.zero),
    'zero timeout',
  );
  _expectSyncThrow<ArgumentError>(() => ItemRef('other', '42'), 'item kind');
  _expectSyncThrow<ArgumentError>(() => ItemRef('track', '01'), 'item id');
  _expectSyncThrow<ArgumentError>(
    () => LoadRef('6', '18446744073709551616'),
    'load serial',
  );
  _check(
    ItemRef('track', '18446744073709551615').id == '18446744073709551615',
    'max u64 item id accepted',
  );
  await client.connect('6');
  await client.attach();
  client.detach();
}

Future<void> _seekAndPosition() async {
  final load = LoadRef('6', '12');
  final events = <BridgeEvent>[];
  var step = 0;
  final transport = _scriptedHost((command) async {
    final id = command['id'] as String;
    final session = command['session'] as String;
    final op = command['op'] as String;
    step += 1;
    if (op == 'seek' && step == 1) {
      return [
        _result(
          id,
          session,
          'applied',
          change: null,
          value: <String, Object?>{
            'load': <String, Object?>{'session': '6', 'serial': '12'},
            'target_ms': '90000',
            'serial': '5',
          },
        ),
        _eventLine(session, '1', <String, Object?>{
          'kind': 'position',
          'load': <String, Object?>{'session': '6', 'serial': '12'},
          'seek_serial': '5',
        }),
      ];
    }
    if (op == 'seek' && step == 2) {
      // Unconfirmed pending seek (no position event yet).
      return [
        _result(
          id,
          session,
          'applied',
          change: null,
          value: <String, Object?>{
            'load': <String, Object?>{'session': '6', 'serial': '12'},
            'target_ms': '100000',
            'serial': '6',
          },
        ),
      ];
    }
    if (op == 'position' && step == 3) {
      return [
        _result(
          id,
          session,
          'applied',
          change: <String, Object?>{
            'kind': 'position',
            'load': <String, Object?>{'session': '6', 'serial': '12'},
          },
        ),
        _eventLine(session, '2', <String, Object?>{
          'kind': 'position',
          'load': <String, Object?>{'session': '6', 'serial': '12'},
        }),
      ];
    }
    if (op == 'position' && step == 4) {
      // Superseded sample yields null change and no event.
      return [_result(id, session, 'applied', change: null)];
    }
    if (op == 'seek' && step == 5) {
      return [_result(id, session, 'refused', refusal: 'stale_load')];
    }
    throw StateError('unexpected step $step ($op)');
  });
  final client = BridgeClient(transport.exchange, onEvent: events.add);
  await client.connect('6');
  await client.attach();

  final confirmed = await client.seek(load, '90000');
  _check(
    confirmed.confirmed &&
        confirmed.load == load &&
        confirmed.targetMs == '90000' &&
        confirmed.serial == '5',
    'confirmed seek',
  );
  _check(events.length == 1 && events.single.seq == '1', 'seek event emitted');

  final pending = await client.seek(load, '100000');
  _check(!pending.confirmed && pending.serial == '6', 'unconfirmed seek');

  final moved = await client.reportPosition(load, '95000', seekSerial: '5');
  _check(moved.changed && moved.load == load, 'applied position');
  _check(events.length == 2 && events.last.seq == '2', 'position event');

  final superseded = await client.reportPosition(load, '100', seekSerial: '4');
  _check(!superseded.changed && superseded.load == null, 'superseded position');

  final refused = await _expectThrows<BridgeRefusedException>(
    () => client.seek(LoadRef('6', '11'), '1000'),
    'stale load refusal',
  );
  _check(refused.refusal == 'stale_load', 'stale_load code');
  client.detach();
}

Future<void> _seekAndPositionValidation() async {
  final load = LoadRef('6', '12');
  final events = <BridgeEvent>[];
  var mode = 0;
  final transport = _scriptedHost((command) async {
    final id = command['id'] as String;
    final session = command['session'] as String;
    mode += 1;
    switch (mode) {
      case 1:
        // Mismatched target_ms in seek reply must suppress its event.
        return [
          _result(
            id,
            session,
            'applied',
            change: null,
            value: <String, Object?>{
              'load': <String, Object?>{'session': '6', 'serial': '12'},
              'target_ms': '80000',
              'serial': '5',
            },
          ),
          _eventLine(session, '1', <String, Object?>{
            'kind': 'position',
            'load': <String, Object?>{'session': '6', 'serial': '12'},
            'seek_serial': '5',
          }),
        ];
      case 2:
        // Mismatched seek_serial in position event must suppress it.
        return [
          _result(
            id,
            session,
            'applied',
            change: null,
            value: <String, Object?>{
              'load': <String, Object?>{'session': '6', 'serial': '12'},
              'target_ms': '90000',
              'serial': '5',
            },
          ),
          _eventLine(session, '1', <String, Object?>{
            'kind': 'position',
            'load': <String, Object?>{'session': '6', 'serial': '12'},
            'seek_serial': '4',
          }),
        ];
      case 3:
        // Mismatched load in position change must fail and suppress event.
        return [
          _result(
            id,
            session,
            'applied',
            change: <String, Object?>{
              'kind': 'position',
              'load': <String, Object?>{'session': '6', 'serial': '99'},
            },
          ),
          _eventLine(session, '1', <String, Object?>{
            'kind': 'position',
            'load': <String, Object?>{'session': '6', 'serial': '12'},
          }),
        ];
      default:
        throw StateError('unexpected mode $mode');
    }
  });
  final client = BridgeClient(transport.exchange, onEvent: events.add);
  await _expectThrows<StateError>(
    () => client.seek(load, '100'),
    'seek while detached',
  );
  await _expectThrows<ArgumentError>(
    () => client.seek(load, '01'),
    'non-canonical target_ms',
  );
  await _expectThrows<ArgumentError>(
    () => client.reportPosition(load, '100', seekSerial: '01'),
    'non-canonical seek_serial',
  );
  await client.connect('6');
  await _expectThrows<StateError>(
    () => client.seek(load, '100'),
    'seek before attach',
  );
  await client.attach();
  await _expectThrows<BridgeProtocolException>(
    () => client.seek(load, '90000'),
    'mismatched seek target',
  );
  await _expectThrows<BridgeProtocolException>(
    () => client.seek(load, '90000'),
    'mismatched seek event serial',
  );
  await _expectThrows<BridgeProtocolException>(
    () => client.reportPosition(load, '95000'),
    'mismatched position load',
  );
  _check(events.isEmpty, 'invalid seek/position replies suppress all events');
  client.detach();
}

Future<void> _reconnectDuringLiveLoadChangeRejectsPreviousEvents() async {
  final load1 = LoadRef('7', '1');
  final load2 = LoadRef('7', '2');
  final inFlightSeek = Completer<List<String>>();
  final inFlightPos = Completer<List<String>>();
  var attachCount = 0;
  var currentLoad = load1;

  final transport = FakeTransport((command) async {
    final id = command['id'] as String;
    final session = command['session'] as String;
    final op = command['op'] as String;
    if (op == 'hello') {
      return [_result(id, session, 'applied', change: null)];
    }
    if (op == 'attach') {
      attachCount += 1;
      return [
        _result(
          id,
          session,
          'applied',
          change: null,
          value: _attachValue(
            session,
            '$attachCount',
            active: <String, Object?>{
              'load': <String, Object?>{
                'session': currentLoad.session,
                'serial': currentLoad.serial,
              },
              'position_ms': currentLoad == load1 ? '0' : '45000',
            },
            playing: <String, Object?>{'kind': 'track', 'id': '42'},
          ),
        ),
      ];
    }
    if (op == 'seek') {
      final args = command['args'] as Map<String, Object?>;
      final load = args['load'] as Map<String, Object?>;
      if (load['serial'] == '1' && attachCount == 1) {
        return inFlightSeek.future;
      }
      if (load['serial'] != currentLoad.serial) {
        return [_result(id, session, 'refused', refusal: 'stale_load')];
      }
      final targetMs = args['target_ms'] as String;
      return [
        _result(
          id,
          session,
          'applied',
          change: null,
          value: <String, Object?>{
            'load': <String, Object?>{
              'session': currentLoad.session,
              'serial': currentLoad.serial,
            },
            'target_ms': targetMs,
            'serial': '2',
          },
        ),
        _eventLine(session, '10', <String, Object?>{
          'kind': 'position',
          'load': <String, Object?>{
            'session': currentLoad.session,
            'serial': currentLoad.serial,
          },
          'seek_serial': '2',
        }),
      ];
    }
    if (op == 'position') {
      final args = command['args'] as Map<String, Object?>;
      final load = args['load'] as Map<String, Object?>;
      if (load['serial'] == '1' && attachCount == 1) {
        return inFlightPos.future;
      }
      if (load['serial'] != currentLoad.serial) {
        return [_result(id, session, 'refused', refusal: 'stale_load')];
      }
      return [
        _result(
          id,
          session,
          'applied',
          change: <String, Object?>{
            'kind': 'position',
            'load': <String, Object?>{
              'session': currentLoad.session,
              'serial': currentLoad.serial,
            },
          },
        ),
        _eventLine(session, '11', <String, Object?>{
          'kind': 'position',
          'load': <String, Object?>{
            'session': currentLoad.session,
            'serial': currentLoad.serial,
          },
        }),
      ];
    }
    throw StateError('unexpected op $op');
  });

  final emitted = <BridgeEvent>[];
  final client = BridgeClient(transport.exchange, onEvent: emitted.add);
  await client.connect('7');
  final snap1 = await client.attach();
  _check(snap1.active?.load == load1, 'initial load1');

  // Issue two commands on generation 1 / load1 that stay in flight across a
  // live load change and client reconnect.
  final pendingSeek = client.seek(load1, '45000');
  final pendingPos = client.reportPosition(load1, '46000', seekSerial: '1');
  final seekRetired = _expectThrows<BridgeRetiredException>(
    () => pendingSeek,
    'seek retired by reconnect during live load change',
  );
  final posRetired = _expectThrows<BridgeRetiredException>(
    () => pendingPos,
    'position retired by reconnect during live load change',
  );

  // Live load changes from load1 to load2 while client reconnects and reattaches.
  currentLoad = load2;
  await client.reconnect('7');
  final snap2 = await client.attach();
  _check(snap2.generation == '2', 'reattached generation 2');
  _check(snap2.active?.load == load2, 'reattached load2');
  _check(snap2.active?.positionMs == '45000', 'reattached position preserved');

  // Late replies carrying load1 events arrive after reconnect and must be dropped.
  inFlightSeek.complete([
    _result(
      '3',
      '7',
      'applied',
      change: null,
      value: <String, Object?>{
        'load': <String, Object?>{'session': '7', 'serial': '1'},
        'target_ms': '45000',
        'serial': '1',
      },
    ),
    _eventLine('7', '1', <String, Object?>{
      'kind': 'position',
      'load': <String, Object?>{'session': '7', 'serial': '1'},
      'seek_serial': '1',
    }),
  ]);
  inFlightPos.complete([
    _result(
      '4',
      '7',
      'applied',
      change: <String, Object?>{
        'kind': 'position',
        'load': <String, Object?>{'session': '7', 'serial': '1'},
      },
    ),
    _eventLine('7', '2', <String, Object?>{
      'kind': 'position',
      'load': <String, Object?>{'session': '7', 'serial': '1'},
    }),
  ]);
  await seekRetired;
  await posRetired;
  await Future<void>.delayed(Duration.zero);
  _check(emitted.isEmpty, 'previous attachment events must be suppressed');

  // Stale load1 command on generation 2 is refused and emits nothing.
  final refused = await _expectThrows<BridgeRefusedException>(
    () => client.seek(load1, '50000'),
    'stale load1 seek on generation 2',
  );
  _check(refused.refusal == 'stale_load', 'expected stale_load refusal');
  _check(emitted.isEmpty, 'refused stale load must emit no event');

  // Fresh load2 seek and position succeed and emit only load2 events.
  final seek2 = await client.seek(load2, '60000');
  _check(seek2.confirmed && seek2.load == load2, 'load2 seek confirmed');
  final pos2 = await client.reportPosition(load2, '61000', seekSerial: '2');
  _check(pos2.changed && pos2.load == load2, 'load2 position applied');
  _check(emitted.length == 2, 'only generation 2 load2 events emitted');
  for (final event in emitted) {
    final load = event.change['load'] as Map<String, Object?>;
    _check(load['serial'] == '2', 'event load serial must be 2');
  }
  client.detach();
}

/// save.set and the playback transport ops: command shapes, applied changes,
/// boundary no-ops, refusals and event correlation.
Future<void> _saveAndPlaybackOps() async {
  final item = ItemRef('track', '42');
  final load = LoadRef('6', '12');
  final events = <BridgeEvent>[];
  var step = 0;
  final transport = _scriptedHost((command) async {
    final id = command['id'] as String;
    final session = command['session'] as String;
    final op = command['op'] as String;
    final args = (command['args'] as Map).cast<String, Object?>();
    step += 1;
    if (op == 'save.set' && step == 1) {
      _check(
        _sameJson(args, {
          'item': {'kind': 'track', 'id': '42'},
          'value': true,
        }),
        'save.set args shape',
      );
      return [
        _result(id, session, 'applied', change: {
          'kind': 'saved',
          'item': {'kind': 'track', 'id': '42'},
        }),
        _eventLine(session, '1', {
          'kind': 'saved',
          'item': {'kind': 'track', 'id': '42'},
        }),
      ];
    }
    if (op == 'save.set' && step == 2) {
      return [_result(id, session, 'applied', change: null)];
    }
    if (op == 'save.set' && step == 3) {
      return [
        _result(id, session, 'applied', change: {
          'kind': 'unsaved',
          'item': {'kind': 'track', 'id': '42'},
        }),
        _eventLine(session, '2', {
          'kind': 'unsaved',
          'item': {'kind': 'track', 'id': '42'},
        }),
      ];
    }
    if (op == 'playback.play' && step == 4) {
      _check(
        _sameJson(args, {
          'entry': {'session': '6', 'serial': '12'},
        }),
        'playback.play args shape',
      );
      return [
        _result(id, session, 'applied', change: {
          'kind': 'playback',
          'playing': {'kind': 'track', 'id': '42'},
          'active': {
            'load': {'session': '6', 'serial': '13'},
            'position_ms': '0',
          },
        }),
        _eventLine(session, '3', {
          'kind': 'playback',
          'playing': {'kind': 'track', 'id': '42'},
          'active': {
            'load': {'session': '6', 'serial': '13'},
            'position_ms': '0',
          },
        }),
      ];
    }
    if (op == 'playback.pause' && step == 5) {
      _check(
        _sameJson(args, {
          'load': {'session': '6', 'serial': '13'},
        }),
        'playback.pause args shape',
      );
      return [
        _result(id, session, 'applied', change: {
          'kind': 'playback',
          'playing': null,
          'active': null,
        }),
        _eventLine(session, '4', {
          'kind': 'playback',
          'playing': null,
          'active': null,
        }),
      ];
    }
    if (op == 'playback.next' && step == 6) {
      // Boundary no-op: null change, no event.
      return [_result(id, session, 'applied', change: null)];
    }
    if (op == 'playback.previous' && step == 7) {
      return [
        _result(id, session, 'applied', change: {
          'kind': 'playback',
          'playing': {'kind': 'track', 'id': '42'},
          'active': {
            'load': {'session': '6', 'serial': '14'},
            'position_ms': '1000',
          },
        }),
        _eventLine(session, '5', {
          'kind': 'playback',
          'playing': {'kind': 'track', 'id': '42'},
          'active': {
            'load': {'session': '6', 'serial': '14'},
            'position_ms': '1000',
          },
        }),
      ];
    }
    if (op == 'save.set' && step == 8) {
      return [_result(id, session, 'refused', refusal: 'stale_client')];
    }
    throw StateError('unexpected step $step ($op)');
  });
  final client = BridgeClient(transport.exchange, onEvent: events.add);
  await client.connect('6');
  await client.attach();

  final saved = await client.setSaved(item, true);
  _check(saved.changed && saved.saved == true, 'save.set applied saved');
  _check(saved.item?.id == '42', 'save.set result item');

  final noop = await client.setSaved(item, true);
  _check(!noop.changed && noop.saved == null, 'save.set no-op');

  final unsaved = await client.setSaved(item, false);
  _check(unsaved.changed && unsaved.saved == false, 'save.set applied unsaved');

  final played = await client.play(load);
  _check(played.changed, 'playback.play applied');
  _check(played.playing?.id == '42', 'playback.play playing item');
  _check(played.active?.load.serial == '13', 'playback.play fresh load');
  _check(played.active?.positionMs == '0', 'playback.play position');

  final paused = await client.pause(LoadRef('6', '13'));
  _check(
    paused.changed && paused.playing == null && paused.active == null,
    'playback.pause applied with null playing/active',
  );

  final boundary = await client.next(LoadRef('6', '13'));
  _check(!boundary.changed, 'playback.next boundary no-op');

  final previous = await client.previous(LoadRef('6', '13'));
  _check(previous.changed, 'playback.previous applied');
  _check(previous.active?.load.serial == '14', 'playback.previous new load');

  final refused = await _expectThrows<BridgeRefusedException>(
    () => client.setSaved(item, true),
    'stale client save.set',
  );
  _check(refused.refusal == 'stale_client', 'save.set stale_client refusal');

  _check(events.length == 5, 'five correlated events emitted');
  _check(events[0].change['kind'] == 'saved', 'event 0 saved');
  _check(events[1].change['kind'] == 'unsaved', 'event 1 unsaved');
  _check(events[2].change['kind'] == 'playback', 'event 2 playback');
  _check(events[3].change['kind'] == 'playback', 'event 3 playback');
  _check(events[4].change['kind'] == 'playback', 'event 4 playback');
  client.detach();
}

/// Strict validation of save.set and playback replies and their events.
Future<void> _saveAndPlaybackValidation() async {
  final item = ItemRef('track', '42');
  final load = LoadRef('6', '12');

  Future<BridgeClient> clientReturning(
    Future<List<String>> Function(Map<String, Object?> command) onOther,
  ) async {
    final client = BridgeClient(_scriptedHost(onOther).exchange);
    await client.connect('6');
    await client.attach();
    return client;
  }

  // A save event carrying a different item fails the request.
  final wrongItem = await clientReturning((command) async {
    final id = command['id'] as String;
    final session = command['session'] as String;
    return [
      _result(id, session, 'applied', change: {
        'kind': 'saved',
        'item': {'kind': 'track', 'id': '42'},
      }),
      _eventLine(session, '1', {
        'kind': 'saved',
        'item': {'kind': 'track', 'id': '99'},
      }),
    ];
  });
  await _expectThrows<BridgeProtocolException>(
    () => wrongItem.setSaved(item, true),
    'save event with a different item',
  );
  wrongItem.detach();

  // A save change carrying a different item fails the request.
  final wrongChange = await clientReturning((command) async {
    final id = command['id'] as String;
    final session = command['session'] as String;
    return [
      _result(id, session, 'applied', change: {
        'kind': 'saved',
        'item': {'kind': 'track', 'id': '99'},
      }),
    ];
  });
  await _expectThrows<BridgeProtocolException>(
    () => wrongChange.setSaved(item, true),
    'save change with a different item',
  );
  wrongChange.detach();

  // A playback event that contradicts the reply transition fails the request.
  final wrongEvent = await clientReturning((command) async {
    final id = command['id'] as String;
    final session = command['session'] as String;
    return [
      _result(id, session, 'applied', change: {
        'kind': 'playback',
        'playing': null,
        'active': null,
      }),
      _eventLine(session, '1', {
        'kind': 'playback',
        'playing': {'kind': 'track', 'id': '42'},
        'active': {
          'load': {'session': '6', 'serial': '13'},
          'position_ms': '0',
        },
      }),
    ];
  });
  await _expectThrows<BridgeProtocolException>(
    () => wrongEvent.pause(load),
    'playback event contradicting the reply',
  );
  wrongEvent.detach();

  // A playback active load on a foreign session fails the request.
  final wrongSession = await clientReturning((command) async {
    final id = command['id'] as String;
    final session = command['session'] as String;
    return [
      _result(id, session, 'applied', change: {
        'kind': 'playback',
        'playing': {'kind': 'track', 'id': '42'},
        'active': {
          'load': {'session': '99', 'serial': '13'},
          'position_ms': '0',
        },
      }),
    ];
  });
  await _expectThrows<BridgeProtocolException>(
    () => wrongSession.play(load),
    'playback active load on a foreign session',
  );
  wrongSession.detach();

  // Playback ops require a prior attach.
  final detached = BridgeClient(_scriptedHost((command) async {
    throw StateError('unexpected command');
  }).exchange);
  await detached.connect('6');
  await _expectThrows<StateError>(
    () => detached.next(load),
    'next before attach',
  );
  await _expectThrows<StateError>(
    () => detached.setSaved(item, true),
    'setSaved before attach',
  );
  detached.detach();
}

/// Queue operations (`queue.list`, `queue.enqueue`, `queue.remove`) and
/// paginated saved reads (`library.saved_page`) through BridgeClient, including
/// push event generation fencing for `enqueued` and `removed`.
Future<void> _queueAndSavedPageOps() async {
  final events = <BridgeEvent>[];
  final streamEvents = <BridgeEvent>[];
  var step = 0;
  final transport = _scriptedHost((command) async {
    step += 1;
    final id = command['id'] as String;
    final session = command['session'] as String;
    final op = command['op'] as String;
    final args = command['args'] as Map<String, Object?>;
    if (op == 'queue.list' && step == 1) {
      _check(args.isEmpty, 'queue.list empty args');
      return [
        _result(
          id,
          session,
          'applied',
          change: null,
          value: {
            'entries': [
              {
                'entry': {'session': session, 'serial': '1'},
                'track_id': '42',
              },
            ],
            'selected': {'session': session, 'serial': '1'},
            'active': {
              'load': {'session': session, 'serial': '12'},
              'position_ms': '1000',
            },
          },
        ),
      ];
    }
    if (op == 'queue.enqueue' && step == 2) {
      _check(_sameJson(args, {'track_id': '43'}), 'queue.enqueue args');
      final change = {
        'kind': 'enqueued',
        'entry': {'session': session, 'serial': '2'},
        'track_id': '43',
        'queue_len': '2',
      };
      return [
        _result(id, session, 'applied', change: change),
        _eventLine(session, '1', change),
      ];
    }
    if (op == 'queue.remove' && step == 3) {
      _check(
        _sameJson(args, {
          'entry': {'session': session, 'serial': '2'},
        }),
        'queue.remove args',
      );
      final change = {
        'kind': 'removed',
        'entry': {'session': session, 'serial': '2'},
        'queue_len': '1',
      };
      return [
        _result(id, session, 'applied', change: change),
        _eventLine(session, '2', change),
      ];
    }
    if (op == 'queue.remove' && step == 4) {
      return [_result(id, session, 'applied', change: null)];
    }
    if (op == 'queue.remove' && step == 5) {
      return [_result(id, session, 'refused', refusal: 'stale_load')];
    }
    if (op == 'library.saved_page' && step == 6) {
      _check(
        _sameJson(args, {'start': '0', 'limit': '1'}),
        'saved_page first args omit revision',
      );
      return [
        _result(
          id,
          session,
          'applied',
          change: null,
          value: {
            'revision': '4',
            'total': '2',
            'has_more': true,
            'rows': [
              {
                'item': {'kind': 'track', 'id': '42'},
                'favorite': true,
              },
            ],
          },
        ),
      ];
    }
    if (op == 'library.saved_page' && step == 7) {
      _check(
        _sameJson(args, {'start': '1', 'limit': '1', 'revision': '4'}),
        'saved_page continuation args carry revision',
      );
      return [
        _result(
          id,
          session,
          'applied',
          change: null,
          value: {
            'revision': '4',
            'total': '2',
            'has_more': false,
            'rows': [
              {
                'item': {'kind': 'album', 'id': '7'},
                'favorite': false,
              },
            ],
          },
        ),
      ];
    }
    if (op == 'library.saved_page' && step == 8) {
      return [_result(id, session, 'refused', refusal: 'stale_revision')];
    }
    throw StateError('unexpected step $step ($op)');
  });
  final client = BridgeClient(transport.exchange, onEvent: events.add);
  final sub = client.events.listen(streamEvents.add);
  try {
    await client.connect('6');
    await client.attach();

    final list = await client.queueList();
    _check(list.entries.length == 1, 'queueList entry count');
    _check(list.entries.single.trackId == '42', 'queueList trackId');
    _check(list.selected == LoadRef('6', '1'), 'queueList selected');
    _check(list.active?.positionMs == '1000', 'queueList active position');

    final enq = await client.enqueueTrack('43');
    _check(enq.entry == LoadRef('6', '2'), 'enqueueTrack entry');
    _check(enq.trackId == '43' && enq.queueLen == '2', 'enqueueTrack fields');

    final rem = await client.removeQueueEntry(LoadRef('6', '2'));
    _check(rem.changed && rem.entry == LoadRef('6', '2'), 'removeQueueEntry');
    _check(rem.queueLen == '1', 'removeQueueEntry queueLen');

    final noopRem = await client.removeQueueEntry(LoadRef('6', '2'));
    _check(!noopRem.changed && noopRem.entry == null, 'removeQueueEntry noop');

    final staleRem = await _expectThrows<BridgeRefusedException>(
      () => client.removeQueueEntry(LoadRef('6', '99')),
      'stale_load queue.remove',
    );
    _check(staleRem.refusal == 'stale_load', 'queue.remove stale_load');

    final page1 = await client.savedPage(start: '0', limit: '1');
    _check(page1.revision == '4' && page1.total == '2', 'savedPage 1 header');
    _check(page1.hasMore && page1.rows.length == 1, 'savedPage 1 hasMore');
    _check(page1.rows.single.item.id == '42' && page1.rows.single.favorite, 'savedPage 1 row');

    final page2 = await client.savedPage(
      start: '1',
      limit: '1',
      revision: page1.revision,
    );
    _check(!page2.hasMore && page2.rows.length == 1, 'savedPage 2 end');
    _check(
      page2.rows.single.item.kind == 'album' &&
          page2.rows.single.item.id == '7' &&
          !page2.rows.single.favorite,
      'savedPage 2 row',
    );

    final staleRev = await _expectThrows<BridgeRefusedException>(
      () => client.savedPage(start: '0', limit: '2', revision: '4'),
      'stale_revision savedPage',
    );
    _check(staleRev.refusal == 'stale_revision', 'savedPage stale_revision');

    // Push events for enqueued and removed pass only for the active generation.
    final gen = client.generation!;
    client.deliverPushEvent(
      gen,
      BridgeEvent(
        seq: '10',
        change: {
          'kind': 'enqueued',
          'entry': {'session': '6', 'serial': '9'},
          'track_id': '44',
          'queue_len': '2',
        },
      ),
    );
    client.deliverPushEvent(
      '999',
      BridgeEvent(
        seq: '11',
        change: {
          'kind': 'removed',
          'entry': {'session': '6', 'serial': '9'},
          'queue_len': '1',
        },
      ),
    );
    await Future<void>.delayed(Duration.zero);
    _check(events.length == 2, 'two command events via onEvent');
    _check(events[0].change['kind'] == 'enqueued', 'event 0 enqueued');
    _check(events[1].change['kind'] == 'removed', 'event 1 removed');
    _check(streamEvents.length == 3, 'two command events + one current-gen push');
    _check(streamEvents[2].change['kind'] == 'enqueued', 'pushed enqueued event');
  } finally {
    await sub.cancel();
    await client.close();
    client.detach();
  }
}

/// Strict validation of queue.list, queue.enqueue, queue.remove, and
/// library.saved_page replies, events, and input arguments.
Future<void> _queueAndSavedPageValidation() async {
  Future<BridgeClient> clientReturning(
    Future<List<String>> Function(Map<String, Object?> command) onOther,
  ) async {
    final client = BridgeClient(_scriptedHost(onOther).exchange);
    await client.connect('6');
    await client.attach();
    return client;
  }

  // Foreign session in queue.list entry fails.
  final foreignEntry = await clientReturning((command) async {
    final id = command['id'] as String;
    final session = command['session'] as String;
    return [
      _result(
        id,
        session,
        'applied',
        change: null,
        value: {
          'entries': [
            {
              'entry': {'session': '99', 'serial': '1'},
              'track_id': '42',
            },
          ],
          'selected': null,
          'active': null,
        },
      ),
    ];
  });
  await _expectThrows<BridgeProtocolException>(
    () => foreignEntry.queueList(),
    'queue.list entry on foreign session',
  );
  foreignEntry.detach();

  // Mismatched enqueued event suppresses emission and fails.
  final emitted = <BridgeEvent>[];
  final badEnqEvent = BridgeClient(
    _scriptedHost((command) async {
      final id = command['id'] as String;
      final session = command['session'] as String;
      return [
        _result(
          id,
          session,
          'applied',
          change: {
            'kind': 'enqueued',
            'entry': {'session': session, 'serial': '2'},
            'track_id': '43',
            'queue_len': '2',
          },
        ),
        _eventLine(session, '1', {
          'kind': 'enqueued',
          'entry': {'session': session, 'serial': '2'},
          'track_id': '99',
          'queue_len': '2',
        }),
      ];
    }).exchange,
    onEvent: emitted.add,
  );
  await badEnqEvent.connect('6');
  await badEnqEvent.attach();
  await _expectThrows<BridgeProtocolException>(
    () => badEnqEvent.enqueueTrack('43'),
    'enqueued event with wrong track_id',
  );
  _check(emitted.isEmpty, 'suppressed mismatched enqueued event');
  badEnqEvent.detach();

  // Mismatched removed entry fails.
  final badRemove = await clientReturning((command) async {
    final id = command['id'] as String;
    final session = command['session'] as String;
    return [
      _result(
        id,
        session,
        'applied',
        change: {
          'kind': 'removed',
          'entry': {'session': session, 'serial': '9'},
          'queue_len': '1',
        },
      ),
    ];
  });
  await _expectThrows<BridgeProtocolException>(
    () => badRemove.removeQueueEntry(LoadRef('6', '2')),
    'queue.remove with wrong entry',
  );
  badRemove.detach();

  // Mismatched saved_page revision fails when caller pinned revision.
  final badRev = await clientReturning((command) async {
    final id = command['id'] as String;
    final session = command['session'] as String;
    return [
      _result(
        id,
        session,
        'applied',
        change: null,
        value: {
          'revision': '5',
          'total': '0',
          'has_more': false,
          'rows': <Object?>[],
        },
      ),
    ];
  });
  await _expectThrows<BridgeProtocolException>(
    () => badRev.savedPage(start: '0', limit: '1', revision: '4'),
    'saved_page reply with mismatched revision',
  );
  badRev.detach();

  // Unattached / invalid u64 checks.
  final unattached = BridgeClient(_scriptedHost((_) async {
    throw StateError('unexpected command');
  }).exchange);
  await unattached.connect('6');
  await _expectThrows<StateError>(
    () => unattached.queueList(),
    'queueList before attach',
  );
  await _expectThrows<StateError>(
    () => unattached.enqueueTrack('42'),
    'enqueueTrack before attach',
  );
  await _expectThrows<StateError>(
    () => unattached.removeQueueEntry(LoadRef('6', '1')),
    'removeQueueEntry before attach',
  );
  await _expectThrows<StateError>(
    () => unattached.savedPage(start: '0', limit: '1'),
    'savedPage before attach',
  );
  await _expectThrows<ArgumentError>(
    () => unattached.enqueueTrack('01'),
    'enqueueTrack non-canonical u64',
  );
  await _expectThrows<ArgumentError>(
    () => unattached.savedPage(start: '-1', limit: '1'),
    'savedPage negative start',
  );
  await _expectThrows<ArgumentError>(
    () => unattached.savedPage(start: '0', limit: '1', revision: '01'),
    'savedPage non-canonical revision',
  );
  unattached.detach();
}

/// Queue reorder (`queue.move`) and playback mode (`queue.mode`) ops,
/// including move-to-end, no-ops, `stale_load`, and push-event fencing.
Future<void> _queueMoveAndModeOps() async {
  final events = <BridgeEvent>[];
  final streamEvents = <BridgeEvent>[];
  var step = 0;
  final transport = _scriptedHost((command) async {
    step += 1;
    final id = command['id'] as String;
    final session = command['session'] as String;
    final op = command['op'] as String;
    final args = command['args'] as Map<String, Object?>;
    if (op == 'queue.move' && step == 1) {
      _check(
        _sameJson(args, {
          'entry': {'session': session, 'serial': '2'},
          'before': {'session': session, 'serial': '1'},
        }),
        'queue.move before args',
      );
      final change = {
        'kind': 'queue_moved',
        'entry': {'session': session, 'serial': '2'},
        'before': {'session': session, 'serial': '1'},
      };
      return [
        _result(id, session, 'applied', change: change),
        _eventLine(session, '1', change),
      ];
    }
    if (op == 'queue.move' && step == 2) {
      _check(
        _sameJson(args, {
          'entry': {'session': session, 'serial': '2'},
          'before': null,
        }),
        'queue.move to-end args',
      );
      final change = {
        'kind': 'queue_moved',
        'entry': {'session': session, 'serial': '2'},
        'before': null,
      };
      return [
        _result(id, session, 'applied', change: change),
        _eventLine(session, '2', change),
      ];
    }
    if (op == 'queue.move' && step == 3) {
      return [_result(id, session, 'applied', change: null)];
    }
    if (op == 'queue.move' && step == 4) {
      return [_result(id, session, 'refused', refusal: 'stale_load')];
    }
    if (op == 'queue.mode' && step == 5) {
      _check(_sameJson(args, {'repeat': 'all'}), 'queue.mode repeat-only args');
      final change = {'kind': 'queue_mode', 'shuffle': false, 'repeat': 'all'};
      return [
        _result(id, session, 'applied', change: change),
        _eventLine(session, '3', change),
      ];
    }
    if (op == 'queue.mode' && step == 6) {
      _check(
        _sameJson(args, {'shuffle': true, 'repeat': 'one'}),
        'queue.mode both args',
      );
      final change = {'kind': 'queue_mode', 'shuffle': true, 'repeat': 'one'};
      return [
        _result(id, session, 'applied', change: change),
        _eventLine(session, '4', change),
      ];
    }
    if (op == 'queue.mode' && step == 7) {
      return [_result(id, session, 'applied', change: null)];
    }
    throw StateError('unexpected step $step ($op)');
  });

  final client = BridgeClient(transport.exchange, onEvent: events.add);
  final sub = client.events.listen(streamEvents.add);
  try {
    await client.connect('6');
    await client.attach();

    final moved = await client.moveQueueEntry(
      LoadRef('6', '2'),
      before: LoadRef('6', '1'),
    );
    _check(
      moved.changed &&
          moved.entry == LoadRef('6', '2') &&
          moved.before == LoadRef('6', '1'),
      'queue.move before result',
    );

    final toEnd = await client.moveQueueEntry(LoadRef('6', '2'));
    _check(
      toEnd.changed && toEnd.entry == LoadRef('6', '2') && toEnd.before == null,
      'queue.move to-end result',
    );

    final noopMove = await client.moveQueueEntry(LoadRef('6', '2'));
    _check(!noopMove.changed && noopMove.entry == null, 'queue.move noop');

    final staleMove = await _expectThrows<BridgeRefusedException>(
      () => client.moveQueueEntry(LoadRef('6', '99')),
      'stale_load queue.move',
    );
    _check(staleMove.refusal == 'stale_load', 'queue.move stale_load');

    final rep = await client.setQueueMode(repeat: 'all');
    _check(
      rep.changed && rep.shuffle == false && rep.repeat == 'all',
      'queue.mode repeat',
    );

    final both = await client.setQueueMode(shuffle: true, repeat: 'one');
    _check(
      both.changed && both.shuffle == true && both.repeat == 'one',
      'queue.mode both',
    );

    final noopMode = await client.setQueueMode(shuffle: true);
    _check(!noopMode.changed && noopMode.shuffle == null, 'queue.mode noop');

    // Push event generation fencing for queue_mode.
    final gen = client.generation!;
    client.deliverPushEvent(
      gen,
      BridgeEvent(
        seq: '20',
        change: {'kind': 'queue_mode', 'shuffle': false, 'repeat': 'off'},
      ),
    );
    client.deliverPushEvent(
      '999',
      BridgeEvent(
        seq: '21',
        change: {'kind': 'queue_mode', 'shuffle': true, 'repeat': 'all'},
      ),
    );
    await Future<void>.delayed(Duration.zero);
    _check(events.length == 4, 'four command events for queue move/mode');
    _check(streamEvents.length == 5, 'four command + one current-gen push');
  } finally {
    await sub.cancel();
    await client.close();
    client.detach();
  }
}

/// Playlist CRUD and paging ops (`playlist.list`, `playlist.create`,
/// `playlist.rename`, `playlist.add`, `playlist.page`, `playlist.move`,
/// `playlist.remove`) with refusals and event correlation.
Future<void> _playlistOps() async {
  final events = <BridgeEvent>[];
  var step = 0;
  final transport = _scriptedHost((command) async {
    step += 1;
    final id = command['id'] as String;
    final session = command['session'] as String;
    final op = command['op'] as String;
    final args = command['args'] as Map<String, Object?>;
    if (op == 'playlist.list' && step == 1) {
      _check(args.isEmpty, 'playlist.list empty args');
      return [
        _result(
          id,
          session,
          'applied',
          change: null,
          value: {'playlists': <Object?>[]},
        ),
      ];
    }
    if (op == 'playlist.create' && step == 2) {
      _check(_sameJson(args, {'name': '  Road  '}), 'playlist.create args');
      final change = {
        'kind': 'playlist_created',
        'playlist': '1',
        'name': 'Road',
        'revision': '0',
      };
      return [
        _result(id, session, 'applied', change: change),
        _eventLine(session, '1', change),
      ];
    }
    if (op == 'playlist.create' && step == 3) {
      return [_result(id, session, 'refused', refusal: 'invalid_name')];
    }
    if (op == 'playlist.rename' && step == 4) {
      _check(
        _sameJson(args, {'playlist': '1', 'name': 'Trip', 'revision': '0'}),
        'playlist.rename args',
      );
      final change = {
        'kind': 'playlist_renamed',
        'playlist': '1',
        'name': 'Trip',
        'revision': '1',
      };
      return [
        _result(id, session, 'applied', change: change),
        _eventLine(session, '2', change),
      ];
    }
    if (op == 'playlist.rename' && step == 5) {
      return [_result(id, session, 'applied', change: null)];
    }
    if (op == 'playlist.add' && step == 6) {
      _check(
        _sameJson(args, {'playlist': '1', 'track_id': '42', 'revision': '1'}),
        'playlist.add args',
      );
      final change = {
        'kind': 'playlist_added',
        'playlist': '1',
        'entry': {'session': session, 'serial': '1'},
        'track_id': '42',
        'revision': '2',
      };
      return [
        _result(id, session, 'applied', change: change),
        _eventLine(session, '3', change),
      ];
    }
    if (op == 'playlist.page' && step == 7) {
      _check(
        _sameJson(args, {
          'playlist': '1',
          'revision': '2',
          'start': '0',
          'limit': '1',
        }),
        'playlist.page args',
      );
      return [
        _result(
          id,
          session,
          'applied',
          change: null,
          value: {
            'rows': [
              {
                'entry': {'session': session, 'serial': '1'},
                'track_id': '42',
              },
            ],
            'total': '2',
            'has_more': true,
          },
        ),
      ];
    }
    if (op == 'playlist.move' && step == 8) {
      _check(
        _sameJson(args, {
          'playlist': '1',
          'entry': {'session': session, 'serial': '2'},
          'before': {'session': session, 'serial': '1'},
          'revision': '2',
        }),
        'playlist.move args',
      );
      final change = {
        'kind': 'playlist_moved',
        'playlist': '1',
        'entry': {'session': session, 'serial': '2'},
        'before': {'session': session, 'serial': '1'},
        'revision': '3',
      };
      return [
        _result(id, session, 'applied', change: change),
        _eventLine(session, '4', change),
      ];
    }
    if (op == 'playlist.move' && step == 9) {
      return [_result(id, session, 'applied', change: null)];
    }
    if (op == 'playlist.remove' && step == 10) {
      _check(
        _sameJson(args, {
          'playlist': '1',
          'entry': {'session': session, 'serial': '2'},
          'revision': '3',
        }),
        'playlist.remove args',
      );
      final change = {
        'kind': 'playlist_removed',
        'playlist': '1',
        'entry': {'session': session, 'serial': '2'},
        'revision': '4',
      };
      return [
        _result(id, session, 'applied', change: change),
        _eventLine(session, '5', change),
      ];
    }
    if (op == 'playlist.remove' && step == 11) {
      return [_result(id, session, 'refused', refusal: 'missing_occurrence')];
    }
    if (op == 'playlist.list' && step == 12) {
      return [
        _result(
          id,
          session,
          'applied',
          change: null,
          value: {
            'playlists': [
              {'id': '1', 'name': 'Trip', 'revision': '4', 'count': '1'},
            ],
          },
        ),
      ];
    }
    throw StateError('unexpected step $step ($op)');
  });

  final client = BridgeClient(transport.exchange, onEvent: events.add);
  await client.connect('6');
  await client.attach();

  final empty = await client.playlistList();
  _check(empty.playlists.isEmpty, 'initial playlistList empty');

  final created = await client.createPlaylist('  Road  ');
  _check(
    created.playlist == '1' && created.name == 'Road' && created.revision == '0',
    'playlist.create trimmed name',
  );

  final badName = await _expectThrows<BridgeRefusedException>(
    () => client.createPlaylist('   '),
    'blank playlist name',
  );
  _check(badName.refusal == 'invalid_name', 'invalid_name refusal');

  final renamed = await client.renamePlaylist(
    playlist: '1',
    name: 'Trip',
    revision: '0',
  );
  _check(
    renamed.changed && renamed.name == 'Trip' && renamed.revision == '1',
    'playlist.rename applied',
  );

  final noopRename = await client.renamePlaylist(
    playlist: '1',
    name: 'Trip',
    revision: '1',
  );
  _check(!noopRename.changed && noopRename.name == null, 'playlist.rename noop');

  final added = await client.addPlaylistTrack(
    playlist: '1',
    trackId: '42',
    revision: '1',
  );
  _check(
    added.entry == LoadRef('6', '1') &&
        added.trackId == '42' &&
        added.revision == '2',
    'playlist.add applied',
  );

  final page = await client.playlistPage(
    playlist: '1',
    revision: '2',
    start: '0',
    limit: '1',
  );
  _check(
    page.total == '2' &&
        page.hasMore &&
        page.rows.single.entry == LoadRef('6', '1') &&
        page.rows.single.trackId == '42',
    'playlist.page result',
  );

  final moved = await client.movePlaylistEntry(
    playlist: '1',
    entry: LoadRef('6', '2'),
    before: LoadRef('6', '1'),
    revision: '2',
  );
  _check(
    moved.changed &&
        moved.entry == LoadRef('6', '2') &&
        moved.before == LoadRef('6', '1') &&
        moved.revision == '3',
    'playlist.move applied',
  );

  final noopMove = await client.movePlaylistEntry(
    playlist: '1',
    entry: LoadRef('6', '2'),
    before: LoadRef('6', '1'),
    revision: '3',
  );
  _check(!noopMove.changed, 'playlist.move noop');

  final removed = await client.removePlaylistEntry(
    playlist: '1',
    entry: LoadRef('6', '2'),
    revision: '3',
  );
  _check(
    removed.entry == LoadRef('6', '2') && removed.revision == '4',
    'playlist.remove applied',
  );

  final missingOcc = await _expectThrows<BridgeRefusedException>(
    () => client.removePlaylistEntry(
      playlist: '1',
      entry: LoadRef('6', '2'),
      revision: '4',
    ),
    'missing_occurrence playlist.remove',
  );
  _check(
    missingOcc.refusal == 'missing_occurrence',
    'playlist.remove missing_occurrence',
  );

  final listed = await client.playlistList();
  _check(
    listed.playlists.single ==
        PlaylistSummary(id: '1', name: 'Trip', revision: '4', count: '1'),
    'playlistList populated',
  );
  _check(events.length == 5, 'five playlist events emitted');
  client.detach();
}

/// Bookmark (`bookmark.list`, `bookmark.add`, `bookmark.remove`) and settings
/// (`settings.get`, `settings.set`) ops, no-ops, refusals, and events.
Future<void> _bookmarkAndSettingsOps() async {
  final events = <BridgeEvent>[];
  var step = 0;
  final transport = _scriptedHost((command) async {
    step += 1;
    final id = command['id'] as String;
    final session = command['session'] as String;
    final op = command['op'] as String;
    final args = command['args'] as Map<String, Object?>;
    if (op == 'bookmark.add' && step == 1) {
      _check(
        _sameJson(args, {
          'id': '1',
          'name': 'Ch 1',
          'edition': '10',
          'section': '2',
          'offset': '15',
        }),
        'bookmark.add passage args',
      );
      final change = {
        'kind': 'bookmark_added',
        'id': '1',
        'name': 'Ch 1',
        'edition': '10',
      };
      return [
        _result(id, session, 'applied', change: change),
        _eventLine(session, '1', change),
      ];
    }
    if (op == 'bookmark.add' && step == 2) {
      _check(
        _sameJson(args, {
          'id': '2',
          'name': 'Pg 42',
          'edition': '20',
          'page': '42',
        }),
        'bookmark.add page args',
      );
      final change = {
        'kind': 'bookmark_added',
        'id': '2',
        'name': 'Pg 42',
        'edition': '20',
      };
      return [
        _result(id, session, 'applied', change: change),
        _eventLine(session, '2', change),
      ];
    }
    if (op == 'bookmark.list' && step == 3) {
      _check(args.isEmpty, 'bookmark.list unfiltered args');
      return [
        _result(
          id,
          session,
          'applied',
          change: null,
          value: {
            'bookmarks': [
              {
                'id': '1',
                'name': 'Ch 1',
                'edition': '10',
                'kind': 'passage',
                'section': '2',
                'offset': '15',
              },
              {
                'id': '2',
                'name': 'Pg 42',
                'edition': '20',
                'kind': 'page',
                'page': '42',
              },
            ],
          },
        ),
      ];
    }
    if (op == 'bookmark.list' && step == 4) {
      _check(_sameJson(args, {'edition': '20'}), 'bookmark.list filtered args');
      return [
        _result(
          id,
          session,
          'applied',
          change: null,
          value: {
            'bookmarks': [
              {
                'id': '2',
                'name': 'Pg 42',
                'edition': '20',
                'kind': 'page',
                'page': '42',
              },
            ],
          },
        ),
      ];
    }
    if (op == 'bookmark.remove' && step == 5) {
      _check(_sameJson(args, {'id': '99'}), 'bookmark.remove absent args');
      return [_result(id, session, 'applied', change: null)];
    }
    if (op == 'bookmark.remove' && step == 6) {
      _check(_sameJson(args, {'id': '1'}), 'bookmark.remove args');
      final change = {'kind': 'bookmark_removed', 'id': '1'};
      return [
        _result(id, session, 'applied', change: change),
        _eventLine(session, '3', change),
      ];
    }
    if (op == 'settings.get' && step == 7) {
      _check(args.isEmpty, 'settings.get empty args');
      return [
        _result(
          id,
          session,
          'applied',
          change: null,
          value: {
            'language': 'en',
            'theme': 'system',
            'region': 'world',
            'disabled_providers': <Object?>[],
          },
        ),
      ];
    }
    if (op == 'settings.set' && step == 8) {
      _check(
        _sameJson(args, {
          'language': 'fr',
          'theme': 'graphite',
          'region': 'FR',
          'provider_id': '2',
          'disabled': true,
        }),
        'settings.set full args',
      );
      final change = {
        'kind': 'settings',
        'language': 'fr',
        'theme': 'graphite',
        'region': 'FR',
        'disabled_providers': ['2'],
      };
      return [
        _result(id, session, 'applied', change: change),
        _eventLine(session, '4', change),
      ];
    }
    if (op == 'settings.set' && step == 9) {
      return [_result(id, session, 'applied', change: null)];
    }
    if (op == 'settings.set' && step == 10) {
      return [_result(id, session, 'refused', refusal: 'invalid_setting')];
    }
    throw StateError('unexpected step $step ($op)');
  });

  final client = BridgeClient(transport.exchange, onEvent: events.add);
  await client.connect('6');
  await client.attach();

  final bm1 = await client.addBookmark(
    id: '1',
    name: 'Ch 1',
    edition: '10',
    section: '2',
    offset: '15',
  );
  _check(
    bm1.id == '1' && bm1.name == 'Ch 1' && bm1.edition == '10',
    'passage bookmark added',
  );

  final bm2 = await client.addBookmark(
    id: '2',
    name: 'Pg 42',
    edition: '20',
    page: '42',
  );
  _check(
    bm2.id == '2' && bm2.name == 'Pg 42' && bm2.edition == '20',
    'page bookmark added',
  );

  final allBm = await client.bookmarkList();
  _check(allBm.bookmarks.length == 2, 'bookmarkList count');
  _check(allBm.bookmarks[0].isPassage && allBm.bookmarks[0].offset == '15', 'row 0 passage');
  _check(allBm.bookmarks[1].isPage && allBm.bookmarks[1].page == '42', 'row 1 page');

  final filteredBm = await client.bookmarkList(edition: '20');
  _check(filteredBm.bookmarks.single.id == '2', 'filtered bookmarkList');

  final noopRem = await client.removeBookmark('99');
  _check(!noopRem.changed && noopRem.id == null, 'absent bookmark remove noop');

  final removed = await client.removeBookmark('1');
  _check(removed.changed && removed.id == '1', 'bookmark removed');

  final defaults = await client.getSettings();
  _check(
    defaults ==
        SettingsSnapshot(
          language: 'en',
          theme: 'system',
          region: 'world',
          disabledProviders: const [],
        ),
    'settings.get defaults',
  );

  final updated = await client.setSettings(
    language: 'fr',
    theme: 'graphite',
    region: 'FR',
    providerId: '2',
    disabled: true,
  );
  _check(
    updated.changed &&
        updated.settings ==
            SettingsSnapshot(
              language: 'fr',
              theme: 'graphite',
              region: 'FR',
              disabledProviders: const ['2'],
            ),
    'settings.set applied',
  );

  final noopSet = await client.setSettings(theme: 'graphite');
  _check(!noopSet.changed && noopSet.settings == null, 'settings.set noop');

  final badSet = await _expectThrows<BridgeRefusedException>(
    () => client.setSettings(region: 'xx'),
    'invalid_setting settings.set',
  );
  _check(badSet.refusal == 'invalid_setting', 'invalid_setting refusal');

  _check(events.length == 4, 'four bookmark/settings events emitted');
  client.detach();
}

/// Strict argument, state, and protocol validation for all 14 Wave 6 ops.
Future<void> _wave6Validation() async {
  Future<BridgeClient> clientReturning(
    Future<List<String>> Function(Map<String, Object?> command) onOther,
  ) async {
    final client = BridgeClient(_scriptedHost(onOther).exchange);
    await client.connect('6');
    await client.attach();
    return client;
  }

  // playlist.page rejecting unexpected revision field.
  final pageWithRev = await clientReturning((command) async {
    final id = command['id'] as String;
    final session = command['session'] as String;
    return [
      _result(
        id,
        session,
        'applied',
        change: null,
        value: {
          'revision': '1',
          'rows': <Object?>[],
          'total': '0',
          'has_more': false,
        },
      ),
    ];
  });
  await _expectThrows<BridgeProtocolException>(
    () => pageWithRev.playlistPage(
      playlist: '1',
      revision: '1',
      start: '0',
      limit: '5',
    ),
    'playlist.page with unexpected revision field',
  );
  pageWithRev.detach();

  // bookmark.list rejecting edition mismatch against caller filter.
  final wrongEd = await clientReturning((command) async {
    final id = command['id'] as String;
    final session = command['session'] as String;
    return [
      _result(
        id,
        session,
        'applied',
        change: null,
        value: {
          'bookmarks': [
            {
              'id': '1',
              'name': 'Wrong Ed',
              'edition': '99',
              'kind': 'page',
              'page': '1',
            },
          ],
        },
      ),
    ];
  });
  await _expectThrows<BridgeProtocolException>(
    () => wrongEd.bookmarkList(edition: '10'),
    'bookmark.list row violating edition filter',
  );
  wrongEd.detach();

  // settings.set event contradicting reply suppresses emission.
  final emitted = <BridgeEvent>[];
  final badSettingsEvent = BridgeClient(
    _scriptedHost((command) async {
      final id = command['id'] as String;
      final session = command['session'] as String;
      return [
        _result(
          id,
          session,
          'applied',
          change: {
            'kind': 'settings',
            'language': 'fr',
            'theme': 'zinc',
            'region': 'world',
            'disabled_providers': <Object?>[],
          },
        ),
        _eventLine(session, '1', {
          'kind': 'settings',
          'language': 'en',
          'theme': 'zinc',
          'region': 'world',
          'disabled_providers': <Object?>[],
        }),
      ];
    }).exchange,
    onEvent: emitted.add,
  );
  await badSettingsEvent.connect('6');
  await badSettingsEvent.attach();
  await _expectThrows<BridgeProtocolException>(
    () => badSettingsEvent.setSettings(language: 'fr', theme: 'zinc'),
    'settings event contradicting reply',
  );
  _check(emitted.isEmpty, 'suppressed mismatched settings event');
  badSettingsEvent.detach();

  // queue.move foreign session in reply entry fails.
  final foreignMove = await clientReturning((command) async {
    final id = command['id'] as String;
    final session = command['session'] as String;
    return [
      _result(
        id,
        session,
        'applied',
        change: {
          'kind': 'queue_moved',
          'entry': {'session': '99', 'serial': '2'},
          'before': null,
        },
      ),
    ];
  });
  await _expectThrows<BridgeProtocolException>(
    () => foreignMove.moveQueueEntry(LoadRef('6', '2')),
    'queue.move reply with foreign session',
  );
  foreignMove.detach();

  // Argument validation and unattached StateError checks.
  final unattached = BridgeClient(_scriptedHost((_) async {
    throw StateError('unexpected command');
  }).exchange);
  await unattached.connect('6');

  await _expectThrows<ArgumentError>(
    () => unattached.setQueueMode(),
    'setQueueMode without shuffle or repeat',
  );
  await _expectThrows<ArgumentError>(
    () => unattached.setQueueMode(repeat: 'bogus'),
    'setQueueMode invalid repeat',
  );
  await _expectThrows<ArgumentError>(
    () => unattached.addBookmark(
      id: '1',
      name: 'x',
      edition: '1',
      page: '1',
      section: '0',
    ),
    'addBookmark mixing page and section',
  );
  await _expectThrows<ArgumentError>(
    () => unattached.addBookmark(id: '1', name: 'x', edition: '1'),
    'addBookmark missing location',
  );
  await _expectThrows<ArgumentError>(
    () => unattached.setSettings(),
    'setSettings with no fields',
  );
  await _expectThrows<ArgumentError>(
    () => unattached.setSettings(providerId: '2'),
    'setSettings providerId without disabled',
  );
  await _expectThrows<ArgumentError>(
    () => unattached.setSettings(theme: 'midnight'),
    'setSettings invalid theme',
  );
  await _expectThrows<StateError>(
    () => unattached.moveQueueEntry(LoadRef('6', '1')),
    'moveQueueEntry before attach',
  );
  await _expectThrows<StateError>(
    () => unattached.setQueueMode(shuffle: true),
    'setQueueMode before attach',
  );
  await _expectThrows<StateError>(
    () => unattached.playlistList(),
    'playlistList before attach',
  );
  await _expectThrows<StateError>(
    () => unattached.playlistPage(
      playlist: '1',
      revision: '0',
      start: '0',
      limit: '1',
    ),
    'playlistPage before attach',
  );
  await _expectThrows<StateError>(
    () => unattached.createPlaylist('A'),
    'createPlaylist before attach',
  );
  await _expectThrows<StateError>(
    () => unattached.renamePlaylist(playlist: '1', name: 'B', revision: '0'),
    'renamePlaylist before attach',
  );
  await _expectThrows<StateError>(
    () => unattached.addPlaylistTrack(playlist: '1', trackId: '42', revision: '0'),
    'addPlaylistTrack before attach',
  );
  await _expectThrows<StateError>(
    () => unattached.removePlaylistEntry(
      playlist: '1',
      entry: LoadRef('6', '1'),
      revision: '0',
    ),
    'removePlaylistEntry before attach',
  );
  await _expectThrows<StateError>(
    () => unattached.movePlaylistEntry(
      playlist: '1',
      entry: LoadRef('6', '1'),
      revision: '0',
    ),
    'movePlaylistEntry before attach',
  );
  await _expectThrows<StateError>(
    () => unattached.bookmarkList(),
    'bookmarkList before attach',
  );
  await _expectThrows<StateError>(
    () => unattached.addBookmark(id: '1', name: 'A', edition: '1', page: '1'),
    'addBookmark before attach',
  );
  await _expectThrows<StateError>(
    () => unattached.removeBookmark('1'),
    'removeBookmark before attach',
  );
  await _expectThrows<StateError>(
    () => unattached.getSettings(),
    'getSettings before attach',
  );
  await _expectThrows<StateError>(
    () => unattached.setSettings(theme: 'zinc'),
    'setSettings before attach',
  );
  unattached.detach();
}

/// Two clients multiplexed onto one session draw strictly increasing request
/// ids from one shared BridgeIdCounter; independent counters would collide.
Future<void> _sharedIdCounter() async {
  final ids = BridgeIdCounter();
  final sentA = <String>[];
  final sentB = <String>[];
  FakeTransport hostFor(List<String> sent) => FakeTransport((command) async {
    sent.add(command['id'] as String);
    final id = command['id'] as String;
    final session = command['session'] as String;
    final op = command['op'] as String;
    if (op == 'hello') {
      return [_result(id, session, 'applied', change: null)];
    }
    if (op == 'attach') {
      return [
        _result(id, session, 'applied',
            change: null, value: _attachValue(session, '1')),
      ];
    }
    return [
      _result(id, session, 'applied', change: {
        'kind': command['args'] is Map &&
                (command['args'] as Map)['value'] == true
            ? 'saved'
            : 'unsaved',
        'item': {'kind': 'track', 'id': '42'},
      }),
    ];
  });
  final transportA = hostFor(sentA);
  final transportB = hostFor(sentB);
  final clientA = BridgeClient(transportA.exchange, ids: ids);
  final clientB = BridgeClient(transportB.exchange, ids: ids);
  final item = ItemRef('track', '42');
  await clientA.connect('6');
  await clientB.connect('6');
  await clientA.attach();
  await clientB.attach();
  await clientA.setSaved(item, true);
  await clientB.setSaved(item, true);
  await clientA.setSaved(item, false);
  final all = [...sentA, ...sentB].map(BigInt.parse).toList();
  _check(all.toSet().length == all.length, 'shared counter ids unique');
  final sorted = [...all]..sort();
  _check(sorted.first == BigInt.one, 'shared counter starts at 1');
  _check(
    sorted.last == BigInt.from(all.length),
    'shared counter ids contiguous',
  );
  for (final sent in [sentA, sentB]) {
    final parsed = sent.map(BigInt.parse).toList();
    for (var i = 1; i < parsed.length; i++) {
      _check(parsed[i] > parsed[i - 1], 'per-client ids strictly increasing');
    }
  }
  _check(sentA.first == '1', 'first id is 1');
  clientA.detach();
  clientB.detach();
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
