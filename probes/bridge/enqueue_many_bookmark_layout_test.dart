import 'dart:async';
import 'dart:convert';

import 'client.dart';
import 'wire.dart';

// Focused tests for `queue.enqueue_many` (batch atomic enqueue, reply and
// event validated against the first track only) and the optional page
// bookmark `layout` (`bookmark.add` argument, `bookmark.list` row decode).
// The transport is scripted: every command is decoded and each step returns
// canned response lines. Run with:
// dart probes/bridge/enqueue_many_bookmark_layout_test.dart

Future<void> main() async {
  await _enqueueManyOps();
  await _enqueueManyBounds();
  await _enqueueManyValidation();
  await _bookmarkAddLayout();
  await _bookmarkListLayout();
  _wireBookmarkLayoutRows();
  print('enqueue-many/bookmark-layout tests passed');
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

/// A protocol-level error envelope, e.g. the `not_ready` answer a batch
/// enqueue receives when the session serial range is exhausted.
String _errorLine(String id, String session, String code) {
  return jsonEncode(<String, Object?>{
    'v': 1,
    'kind': 'error',
    'id': id,
    'session': session,
    'error': code,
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

Map<String, Object?> _enqueuedChange({
  String serial = '9',
  String trackId = '42',
  String queueLen = '3',
}) {
  return <String, Object?>{
    'kind': 'enqueued',
    'entry': <String, Object?>{'session': '6', 'serial': serial},
    'track_id': trackId,
    'queue_len': queueLen,
  };
}

Map<String, Object?> _bookmarkListValue(List<Object?> rows) {
  return <String, Object?>{'bookmarks': rows};
}

Map<String, Object?> _pageRow({String page = '5', Object? layout}) {
  return <String, Object?>{
    'id': '2',
    'name': 'Cover',
    'edition': '8',
    'kind': 'page',
    'page': page,
    if (layout != null) 'layout': layout,
  };
}

/// `queue.enqueue_many` sends every track id and validates the reply and its
/// events against the first track only, exactly like `queue.enqueue`.
Future<void> _enqueueManyOps() async {
  final events = <BridgeEvent>[];
  var step = 0;
  final transport = _scriptedHost((command) async {
    step += 1;
    final id = command['id'] as String;
    final session = command['session'] as String;
    final op = command['op'] as String;
    final args = command['args'] as Map<String, Object?>;
    if (op != 'queue.enqueue_many') throw StateError('unexpected op $op');
    if (step == 1) {
      _check(
        _sameJson(args, {
          'track_ids': ['42', '43', '42'],
        }),
        'enqueueMany args carry every track id (step $step)',
      );
      final change = _enqueuedChange(queueLen: '3');
      return [
        _result(id, session, 'applied', change: change),
        _eventLine(session, '1', change),
      ];
    }
    if (step == 2) {
      _check(
        _sameJson(args, {
          'track_ids': ['7'],
        }),
        'enqueueMany single track args',
      );
      return [
        _result(
          id,
          session,
          'applied',
          change: _enqueuedChange(serial: '10', trackId: '7', queueLen: '4'),
        ),
      ];
    }
    if (step == 3) {
      // Batch exhaustion answers a protocol error, not a refusal.
      return [_errorLine(id, session, 'not_ready')];
    }
    throw StateError('unexpected step $step');
  });
  final client = BridgeClient(transport.exchange, onEvent: events.add);
  await client.connect('6');
  await client.attach();

  final batch = await client.enqueueMany(['42', '43', '42']);
  _check(batch.trackId == '42', 'enqueueMany result carries the first track');
  _check(batch.entry == LoadRef('6', '9'), 'enqueueMany first occurrence');
  _check(batch.queueLen == '3', 'enqueueMany resulting queue length');

  final single = await client.enqueueMany(['7']);
  _check(single.trackId == '7', 'enqueueMany single track result');
  _check(single.entry == LoadRef('6', '10'), 'enqueueMany single occurrence');

  final exhausted = await _expectThrows<BridgeErrorException>(
    () => client.enqueueMany(['42', '43']),
    'enqueueMany exhaustion',
  );
  _check(exhausted.code == 'not_ready', 'enqueueMany exhaustion code');

  _check(events.length == 1, 'one correlated enqueued event emitted');
  _check(events[0].change['kind'] == 'enqueued', 'event kind enqueued');
  client.detach();
}

/// The batch bounds are enforced client-side before any command is sent.
Future<void> _enqueueManyBounds() async {
  final transport = _scriptedHost((command) async {
    throw StateError('unexpected op ${command['op']}');
  });
  final client = BridgeClient(transport.exchange);
  await client.connect('6');
  await client.attach();

  await _expectThrows<ArgumentError>(
    () => client.enqueueMany([]),
    'enqueueMany rejects an empty batch',
  );
  await _expectThrows<ArgumentError>(
    () => client.enqueueMany(List<String>.filled(65, '1')),
    'enqueueMany rejects more than 64 tracks',
  );
  await _expectThrows<ArgumentError>(
    () => client.enqueueMany(['42', '043']),
    'enqueueMany rejects a leading-zero track id',
  );
  await _expectThrows<ArgumentError>(
    () => client.enqueueMany(['42', '18446744073709551616']),
    'enqueueMany rejects an overflowing track id',
  );
  _check(transport.sent.length == 2, 'no batch command left the client');

  // The 64-track upper bound is accepted and sent in one command.
  final accepted = _scriptedHost((command) async {
    final id = command['id'] as String;
    final session = command['session'] as String;
    final args = command['args'] as Map<String, Object?>;
    final trackIds = args['track_ids'] as List<Object?>;
    _check(trackIds.length == 64, 'enqueueMany sends all 64 track ids');
    return [
      _result(
        id,
        session,
        'applied',
        change: _enqueuedChange(trackId: '1', queueLen: '64'),
      ),
    ];
  });
  final wide = BridgeClient(accepted.exchange);
  await wide.connect('6');
  await wide.attach();
  final result = await wide.enqueueMany(
    List<String>.generate(64, (i) => '${i + 1}'),
  );
  _check(result.trackId == '1', 'enqueueMany 64-track first track');
  _check(result.queueLen == '64', 'enqueueMany 64-track queue length');
  wide.detach();
  client.detach();
}

/// Strict validation of `queue.enqueue_many` replies and their events.
Future<void> _enqueueManyValidation() async {
  Future<BridgeClient> clientReturning(
    Future<List<String>> Function(Map<String, Object?> command) onOther, {
    void Function(BridgeEvent event)? onEvent,
  }) async {
    final client = BridgeClient(
      _scriptedHost(onOther).exchange,
      onEvent: onEvent,
    );
    await client.connect('6');
    await client.attach();
    return client;
  }

  // A reply that echoes any track but the first fails the request.
  final wrongTrack = await clientReturning((command) async {
    final id = command['id'] as String;
    final session = command['session'] as String;
    return [
      _result(id, session, 'applied', change: _enqueuedChange(trackId: '43')),
    ];
  });
  await _expectThrows<BridgeProtocolException>(
    () => wrongTrack.enqueueMany(['42', '43']),
    'enqueueMany reply echoing a non-first track',
  );
  wrongTrack.detach();

  // An event that contradicts the reply fails the request and is suppressed.
  final events = <BridgeEvent>[];
  final contradicting = await clientReturning((command) async {
    final id = command['id'] as String;
    final session = command['session'] as String;
    return [
      _result(id, session, 'applied', change: _enqueuedChange()),
      _eventLine(session, '1', _enqueuedChange(serial: '11')),
    ];
  }, onEvent: events.add);
  await _expectThrows<BridgeProtocolException>(
    () => contradicting.enqueueMany(['42', '43']),
    'enqueueMany contradicting event',
  );
  _check(events.isEmpty, 'contradicting enqueued event suppressed');
  contradicting.detach();

  // An occurrence minted on a foreign session fails the request.
  final foreignSession = await clientReturning((command) async {
    final id = command['id'] as String;
    final session = command['session'] as String;
    return [
      _result(
        id,
        session,
        'applied',
        change: <String, Object?>{
          'kind': 'enqueued',
          'entry': <String, Object?>{'session': '7', 'serial': '9'},
          'track_id': '42',
          'queue_len': '3',
        },
      ),
    ];
  });
  await _expectThrows<BridgeProtocolException>(
    () => foreignSession.enqueueMany(['42']),
    'enqueueMany foreign-session occurrence',
  );
  foreignSession.detach();

  // Client-scoped commands require a prior attach.
  final unattached = BridgeClient(
    _scriptedHost((command) async {
      throw StateError('unexpected op ${command['op']}');
    }).exchange,
  );
  await unattached.connect('6');
  await _expectThrows<StateError>(
    () => unattached.enqueueMany(['42']),
    'enqueueMany before attach',
  );
  unattached.detach();
}

/// `bookmark.add` carries an optional layout on page bookmarks only.
Future<void> _bookmarkAddLayout() async {
  var step = 0;
  final transport = _scriptedHost((command) async {
    step += 1;
    final id = command['id'] as String;
    final session = command['session'] as String;
    final op = command['op'] as String;
    final args = command['args'] as Map<String, Object?>;
    if (op != 'bookmark.add') throw StateError('unexpected op $op');
    if (step == 1) {
      _check(
        _sameJson(args, {
          'id': '2',
          'name': 'Cover',
          'edition': '8',
          'page': '5',
          'layout': '3',
        }),
        'bookmark.add page layout args',
      );
    }
    if (step == 2) {
      _check(
        _sameJson(args, {
          'id': '3',
          'name': 'Plain',
          'edition': '8',
          'page': '6',
        }),
        'bookmark.add without layout omits the key',
      );
    }
    if (step == 3) {
      _check(
        _sameJson(args, {
          'id': '4',
          'name': 'Default',
          'edition': '8',
          'page': '7',
          'layout': '0',
        }),
        'bookmark.add sends an explicit zero layout',
      );
    }
    final change = <String, Object?>{
      'kind': 'bookmark_added',
      'id': args['id'],
      'name': args['name'],
      'edition': args['edition'],
    };
    return [
      _result(id, session, 'applied', change: change),
      _eventLine(session, '$step', change),
    ];
  });
  final client = BridgeClient(transport.exchange);
  await client.connect('6');
  await client.attach();

  final withLayout = await client.addBookmark(
    id: '2',
    name: 'Cover',
    edition: '8',
    page: '5',
    layout: '3',
  );
  _check(withLayout.id == '2', 'bookmark.add with layout id');

  final plain = await client.addBookmark(
    id: '3',
    name: 'Plain',
    edition: '8',
    page: '6',
  );
  _check(plain.id == '3', 'bookmark.add without layout id');

  final zeroLayout = await client.addBookmark(
    id: '4',
    name: 'Default',
    edition: '8',
    page: '7',
    layout: '0',
  );
  _check(zeroLayout.id == '4', 'bookmark.add explicit zero layout id');

  await _expectThrows<ArgumentError>(
    () => client.addBookmark(
      id: '5',
      name: 'Passage',
      edition: '8',
      section: '2',
      offset: '15',
      layout: '3',
    ),
    'bookmark.add refuses layout on a passage',
  );
  await _expectThrows<ArgumentError>(
    () => client.addBookmark(
      id: '5',
      name: 'Bad',
      edition: '8',
      page: '5',
      layout: '03',
    ),
    'bookmark.add refuses a non-canonical layout',
  );
  await _expectThrows<ArgumentError>(
    () => client.addBookmark(id: '5', name: 'Bad', edition: '8', layout: '3'),
    'bookmark.add refuses layout without a location',
  );
  _check(transport.sent.length == 5, 'only valid bookmark.add commands sent');
  client.detach();
}

/// `bookmark.list` decodes the optional page layout; absent means layout
/// zero and a present layout must be nonzero.
Future<void> _bookmarkListLayout() async {
  var step = 0;
  final transport = _scriptedHost((command) async {
    step += 1;
    final id = command['id'] as String;
    final session = command['session'] as String;
    final op = command['op'] as String;
    if (op != 'bookmark.list') throw StateError('unexpected op $op');
    if (step == 1) {
      return [
        _result(
          id,
          session,
          'applied',
          change: null,
          value: _bookmarkListValue([
            _pageRow(layout: '3'),
            _pageRow(page: '6', layout: null),
            <String, Object?>{
              'id': '1',
              'name': 'Intro',
              'edition': '8',
              'kind': 'passage',
              'section': '2',
              'offset': '14',
            },
          ]),
        ),
      ];
    }
    // A host that sends an explicit zero layout violates the wire contract.
    return [
      _result(
        id,
        session,
        'applied',
        change: null,
        value: _bookmarkListValue([_pageRow(layout: '0')]),
      ),
    ];
  });
  final client = BridgeClient(transport.exchange);
  await client.connect('6');
  await client.attach();

  final list = await client.bookmarkList();
  _check(list.bookmarks.length == 3, 'bookmarkList row count');
  final laidOut = list.bookmarks[0];
  _check(laidOut.isPage && laidOut.layout == '3', 'page row layout decoded');
  _check(laidOut.page == '5', 'page row page kept');
  final plain = list.bookmarks[1];
  _check(plain.isPage && plain.layout == null, 'absent layout means zero');
  final passage = list.bookmarks[2];
  _check(passage.isPassage && passage.layout == null, 'passage layout null');

  _check(
    laidOut ==
        BookmarkRow(
          id: '2',
          name: 'Cover',
          edition: '8',
          kind: 'page',
          page: '5',
          layout: '3',
        ),
    'BookmarkRow equality includes layout',
  );
  _check(laidOut != plain, 'BookmarkRow inequality separates layout rows');

  await _expectThrows<BridgeProtocolException>(
    () => client.bookmarkList(),
    'bookmarkList rejects an explicit zero layout',
  );
  client.detach();

  // The result type itself refuses a zero layout and a passage layout.
  _expectSyncThrow<ArgumentError>(
    () => BookmarkRow(
      id: '2',
      name: 'Cover',
      edition: '8',
      kind: 'page',
      page: '5',
      layout: '0',
    ),
    'BookmarkRow rejects a zero layout',
  );
  _expectSyncThrow<ArgumentError>(
    () => BookmarkRow(
      id: '1',
      name: 'Intro',
      edition: '8',
      kind: 'passage',
      section: '2',
      offset: '14',
      layout: '3',
    ),
    'BookmarkRow rejects a passage layout',
  );
}

/// The wire decoder accepts a nonzero page layout, keeps decoding the old
/// page row shape, and rejects zero, non-canonical, misplaced, and
/// non-string layouts.
void _wireBookmarkLayoutRows() {
  const head =
      '{"v":1,"kind":"result","id":"39","session":"6","status":"applied","change":null,"value":{"bookmarks":[';

  final withLayout = decodeReply(
    '${head}{"id":"2","name":"Cover","edition":"8","kind":"page","page":"5","layout":"3"}]}}',
  );
  final rows = _object(withLayout['value'])['bookmarks'] as List;
  _check(_object(rows[0])['layout'] == '3', 'wire keeps the page layout');

  final oldShape = decodeReply(
    '${head}{"id":"2","name":"Cover","edition":"8","kind":"page","page":"5"}]}}',
  );
  final oldRows = _object(oldShape['value'])['bookmarks'] as List;
  _check(!_object(oldRows[0]).containsKey('layout'), 'old page row shape');

  _expectSyncThrow<FormatException>(
    () => decodeReply(
      '${head}{"id":"2","name":"Cover","edition":"8","kind":"page","page":"5","layout":"0"}]}}',
    ),
    'wire rejects an explicit zero layout',
  );
  _expectSyncThrow<FormatException>(
    () => decodeReply(
      '${head}{"id":"2","name":"Cover","edition":"8","kind":"page","page":"5","layout":"03"}]}}',
    ),
    'wire rejects a non-canonical layout',
  );
  _expectSyncThrow<FormatException>(
    () => decodeReply(
      '${head}{"id":"2","name":"Cover","edition":"8","kind":"page","page":"5","layout":3}]}}',
    ),
    'wire rejects a non-string layout',
  );
  _expectSyncThrow<FormatException>(
    () => decodeReply(
      '${head}{"id":"1","name":"Intro","edition":"8","kind":"passage","section":"2","offset":"14","layout":"3"}]}}',
    ),
    'wire rejects a layout on a passage row',
  );
  _expectSyncThrow<FormatException>(
    () => decodeReply(
      '${head}{"id":"2","name":"Cover","edition":"8","kind":"page","page":"5","layout":"3","extra":1}]}}',
    ),
    'wire still rejects unknown page row fields',
  );

  // Golden reply produced by the Blood host (app/wire_batch_layout_tests.blood):
  // zero layouts are omitted and nonzero layouts ride along after page.
  final golden = decodeReply(
    '{"v":1,"kind":"result","id":"8","session":"6","status":"applied","change":null,'
    '"value":{"bookmarks":[{"id":"1","name":"Legacy","edition":"7","kind":"page","page":"4"},'
    '{"id":"2","name":"Zero","edition":"7","kind":"page","page":"5"},'
    '{"id":"3","name":"Forty","edition":"7","kind":"page","page":"6","layout":"40"},'
    '{"id":"4","name":"Forty-one","edition":"7","kind":"page","page":"7","layout":"41"},'
    '{"id":"5","name":"Passage","edition":"7","kind":"passage","section":"2","offset":"14"}]}}',
  );
  final goldenRows = _object(golden['value'])['bookmarks'] as List;
  _check(goldenRows.length == 5, 'golden bookmark.list row count');
  _check(
    !_object(goldenRows[0]).containsKey('layout'),
    'golden default layout omitted',
  );
  _check(
    _object(goldenRows[2])['layout'] == '40',
    'golden nonzero layout kept',
  );
  _check(_object(goldenRows[4])['kind'] == 'passage', 'golden passage row');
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
