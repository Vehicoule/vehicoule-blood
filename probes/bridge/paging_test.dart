import 'dart:async';
import 'dart:convert';

import 'client.dart';
import 'wire.dart';

// Focused tests for the paged list aggregations: `queueListPaged` over
// `queue.page`, `playlistListPaged` over `playlist.directory_page`, and
// `bookmarkListPaged` over `bookmark.page`. The transport is scripted: every
// command is decoded and each step returns canned response lines. Coverage:
// multi-page aggregation, includeMode and edition filters, stale snapshot
// fencing, duplicate row detection, malformed replies, bounded walks, and the
// unknown_op fallback to the legacy list ops. Run with:
// dart probes/bridge/paging_test.dart

Future<void> main() async {
  await _queueListPagedMultiPage();
  await _queueListPagedIncludeMode();
  await _queueListPagedStaleRevision();
  await _queueListPagedDuplicates();
  await _queueListPagedMalformed();
  await _queueListPagedUnknownOpFallback();
  await _queueListPagedTotalMismatch();
  await _playlistListPagedMultiPage();
  await _playlistListPagedStaleRevision();
  await _playlistListPagedDuplicates();
  await _playlistListPagedMalformed();
  await _playlistListPagedUnknownOpFallback();
  await _bookmarkListPagedMultiPage();
  await _bookmarkListPagedEditionFilter();
  await _bookmarkListPagedStaleRevision();
  await _bookmarkListPagedDuplicates();
  await _bookmarkListPagedMalformed();
  await _bookmarkListPagedUnknownOpFallback();
  _wireQueuePageValue();
  _wirePlaylistDirectoryPageValue();
  _wireBookmarkPageValue();
  _wireRevisionedRowsDispatch();
  print('paging tests passed');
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

Map<String, Object?> _queuePageRow(String serial, String trackId) {
  return <String, Object?>{
    'entry': <String, Object?>{'session': '6', 'serial': serial},
    'track_id': trackId,
  };
}

Map<String, Object?> _queuePageValue({
  required String revision,
  required String total,
  required bool hasMore,
  required List<Object?> rows,
  Object? selected,
  Object? active,
  Object? shuffle,
  Object? repeat,
}) {
  return <String, Object?>{
    'revision': revision,
    'total': total,
    'has_more': hasMore,
    'rows': rows,
    'selected': selected,
    'active': active,
    if (shuffle != null) 'shuffle': shuffle,
    if (repeat != null) 'repeat': repeat,
  };
}

Map<String, Object?> _playlistSummaryRow(
  String id,
  String name,
  String revision,
  String count,
) {
  return <String, Object?>{
    'id': id,
    'name': name,
    'revision': revision,
    'count': count,
  };
}

Map<String, Object?> _playlistDirectoryPageValue({
  required String revision,
  required String total,
  required bool hasMore,
  required List<Object?> rows,
}) {
  return <String, Object?>{
    'revision': revision,
    'total': total,
    'has_more': hasMore,
    'rows': rows,
  };
}

Map<String, Object?> _bookmarkPageRowPage(
  String id,
  String name,
  String edition,
  String page, {
  String? layout,
}) {
  return <String, Object?>{
    'id': id,
    'name': name,
    'edition': edition,
    'kind': 'page',
    'page': page,
    if (layout != null) 'layout': layout,
  };
}

Map<String, Object?> _bookmarkPageRowPassage(
  String id,
  String name,
  String edition,
  String section,
  String offset,
) {
  return <String, Object?>{
    'id': id,
    'name': name,
    'edition': edition,
    'kind': 'passage',
    'section': section,
    'offset': offset,
  };
}

Map<String, Object?> _bookmarkPageValue({
  required String revision,
  required String total,
  required bool hasMore,
  required List<Object?> rows,
}) {
  return <String, Object?>{
    'revision': revision,
    'total': total,
    'has_more': hasMore,
    'rows': rows,
  };
}

/// `queueListPaged` walks multiple pages, fencing continuations on the first
/// page's revision and aggregating into one [QueueListResult].
Future<void> _queueListPagedMultiPage() async {
  var step = 0;
  final transport = _scriptedHost((command) async {
    step += 1;
    final id = command['id'] as String;
    final session = command['session'] as String;
    final op = command['op'] as String;
    final args = command['args'] as Map<String, Object?>;
    if (op != 'queue.page') throw StateError('unexpected op $op');
    if (step == 1) {
      _check(
        _sameJson(args, {'start': '0', 'limit': '128'}),
        'queue.page first page args (step $step)',
      );
      return [
        _result(
          id,
          session,
          'applied',
          change: null,
          value: _queuePageValue(
            revision: '3',
            total: '3',
            hasMore: true,
            rows: [_queuePageRow('1', '42'), _queuePageRow('2', '7')],
          ),
        ),
      ];
    }
    if (step == 2) {
      _check(
        _sameJson(args, {'start': '2', 'limit': '128', 'revision': '3'}),
        'queue.page continuation carries the first revision',
      );
      return [
        _result(
          id,
          session,
          'applied',
          change: null,
          value: _queuePageValue(
            revision: '3',
            total: '3',
            hasMore: false,
            rows: [_queuePageRow('3', '42')],
          ),
        ),
      ];
    }
    throw StateError('unexpected step $step');
  });
  final client = BridgeClient(transport.exchange);
  await client.connect('6');
  await client.attach();

  final result = await client.queueListPaged();
  _check(result.entries.length == 3, 'queueListPaged aggregates all rows');
  _check(
    result.entries[0] == QueueRow(entry: LoadRef('6', '1'), trackId: '42'),
    'queueListPaged first row',
  );
  _check(
    result.entries[1] == QueueRow(entry: LoadRef('6', '2'), trackId: '7'),
    'queueListPaged second row',
  );
  _check(
    result.entries[2] == QueueRow(entry: LoadRef('6', '3'), trackId: '42'),
    'queueListPaged preserves duplicate track ids across occurrences',
  );
  _check(result.shuffle == null, 'queueListPaged without includeMode');
  _check(result.repeat == null, 'queueListPaged repeat null');
  _check(transport.sent.length == 4, 'hello, attach, two queue.page sends');
  client.detach();
}

/// `queueListPaged(includeMode: true)` carries the flag on every page and
/// reports the first page's modes.
Future<void> _queueListPagedIncludeMode() async {
  var step = 0;
  final transport = _scriptedHost((command) async {
    step += 1;
    final id = command['id'] as String;
    final session = command['session'] as String;
    final op = command['op'] as String;
    final args = command['args'] as Map<String, Object?>;
    if (op != 'queue.page') throw StateError('unexpected op $op');
    if (step == 1) {
      _check(
        _sameJson(args, {'start': '0', 'limit': '128', 'includeMode': true}),
        'queue.page includeMode on first page',
      );
      return [
        _result(
          id,
          session,
          'applied',
          change: null,
          value: _queuePageValue(
            revision: '5',
            total: '2',
            hasMore: true,
            rows: [_queuePageRow('1', '42')],
            shuffle: true,
            repeat: 'all',
          ),
        ),
      ];
    }
    if (step == 2) {
      _check(
        _sameJson(args, {
          'start': '1',
          'limit': '128',
          'revision': '5',
          'includeMode': true,
        }),
        'queue.page includeMode on continuation',
      );
      return [
        _result(
          id,
          session,
          'applied',
          change: null,
          value: _queuePageValue(
            revision: '5',
            total: '2',
            hasMore: false,
            rows: [_queuePageRow('2', '7')],
            shuffle: true,
            repeat: 'all',
          ),
        ),
      ];
    }
    throw StateError('unexpected step $step');
  });
  final client = BridgeClient(transport.exchange);
  await client.connect('6');
  await client.attach();

  final result = await client.queueListPaged(includeMode: true);
  _check(result.entries.length == 2, 'queueListPaged includeMode row count');
  _check(result.shuffle == true, 'queueListPaged shuffle from first page');
  _check(result.repeat == 'all', 'queueListPaged repeat from first page');
  client.detach();
}

/// A `stale_revision` refusal on a continuation page propagates as
/// [BridgeRefusedException]; the client does not silently restart the walk.
Future<void> _queueListPagedStaleRevision() async {
  var step = 0;
  final transport = _scriptedHost((command) async {
    step += 1;
    final id = command['id'] as String;
    final session = command['session'] as String;
    final op = command['op'] as String;
    if (op != 'queue.page') throw StateError('unexpected op $op');
    if (step == 1) {
      return [
        _result(
          id,
          session,
          'applied',
          change: null,
          value: _queuePageValue(
            revision: '1',
            total: '3',
            hasMore: true,
            rows: [_queuePageRow('1', '42'), _queuePageRow('2', '7')],
          ),
        ),
      ];
    }
    // The queue mutated between pages; the host refuses the stale revision.
    return [_result(id, session, 'refused', refusal: 'stale_revision')];
  });
  final client = BridgeClient(transport.exchange);
  await client.connect('6');
  await client.attach();

  final refusal = await _expectThrows<BridgeRefusedException>(
    () => client.queueListPaged(),
    'queueListPaged stale revision',
  );
  _check(refusal.refusal == 'stale_revision', 'stale_revision refusal code');
  _check(transport.sent.length == 4, 'walk stopped at the refusal');
  client.detach();
}

/// A host that returns the same occurrence on two pages fails the walk.
Future<void> _queueListPagedDuplicates() async {
  var step = 0;
  final transport = _scriptedHost((command) async {
    step += 1;
    final id = command['id'] as String;
    final session = command['session'] as String;
    final op = command['op'] as String;
    if (op != 'queue.page') throw StateError('unexpected op $op');
    if (step == 1) {
      return [
        _result(
          id,
          session,
          'applied',
          change: null,
          value: _queuePageValue(
            revision: '1',
            total: '3',
            hasMore: true,
            rows: [_queuePageRow('1', '42'), _queuePageRow('2', '7')],
          ),
        ),
      ];
    }
    // Host bug: repeats occurrence 2 from the first page.
    return [
      _result(
        id,
        session,
        'applied',
        change: null,
        value: _queuePageValue(
          revision: '1',
          total: '3',
          hasMore: false,
          rows: [_queuePageRow('2', '7'), _queuePageRow('3', '9')],
        ),
      ),
    ];
  });
  final client = BridgeClient(transport.exchange);
  await client.connect('6');
  await client.attach();

  await _expectThrows<BridgeProtocolException>(
    () => client.queueListPaged(),
    'queueListPaged duplicate occurrence across pages',
  );
  client.detach();
}

/// Malformed `queue.page` replies fail with [BridgeProtocolException].
Future<void> _queueListPagedMalformed() async {
  Future<BridgeClient> clientReturning(
    Future<List<String>> Function(Map<String, Object?> command) onOther,
  ) async {
    final client = BridgeClient(_scriptedHost(onOther).exchange);
    await client.connect('6');
    await client.attach();
    return client;
  }

  for (final count in [0, 2, 129]) {
    var requests = 0;
    final client = await clientReturning((command) async {
      requests++;
      return [
        _result(
          command['id'] as String,
          '6',
          'applied',
          change: null,
          value: _queuePageValue(
            revision: '1',
            total: count == 0 ? '1' : '$count',
            hasMore: count == 0,
            rows: List.generate(
              count,
              (i) => _queuePageRow(count == 2 ? '1' : '${i + 1}', '42'),
            ),
          ),
        ),
      ];
    });
    await _expectThrows<BridgeProtocolException>(
      () => client.queueListPaged(),
      'queue.page rejects invalid first page of size $count',
    );
    if (requests != 1) throw StateError('Invalid page triggered another read');
    client.detach();
  }

  // Missing value object.
  final noValue = await clientReturning((command) async {
    final id = command['id'] as String;
    final session = command['session'] as String;
    return [_result(id, session, 'applied', change: null)];
  });
  await _expectThrows<BridgeProtocolException>(
    () => noValue.queueListPaged(),
    'queue.page reply without value',
  );
  noValue.detach();

  // Rows carry an entry on a foreign session.
  final foreignSession = await clientReturning((command) async {
    final id = command['id'] as String;
    final session = command['session'] as String;
    return [
      _result(
        id,
        session,
        'applied',
        change: null,
        value: _queuePageValue(
          revision: '1',
          total: '1',
          hasMore: false,
          rows: [
            <String, Object?>{
              'entry': <String, Object?>{'session': '7', 'serial': '1'},
              'track_id': '42',
            },
          ],
        ),
      ),
    ];
  });
  await _expectThrows<BridgeProtocolException>(
    () => foreignSession.queueListPaged(),
    'queue.page row on a foreign session',
  );
  foreignSession.detach();

  // has_more is not a boolean.
  final badHasMore = await clientReturning((command) async {
    final id = command['id'] as String;
    final session = command['session'] as String;
    return [
      _result(
        id,
        session,
        'applied',
        change: null,
        value: <String, Object?>{
          'revision': '1',
          'total': '1',
          'has_more': 'yes',
          'rows': [],
          'selected': null,
          'active': null,
        },
      ),
    ];
  });
  await _expectThrows<BridgeProtocolException>(
    () => badHasMore.queueListPaged(),
    'queue.page non-boolean has_more',
  );
  badHasMore.detach();

  // A revision that changes mid-walk fails the aggregation.
  var step = 0;
  final changingRevision = await clientReturning((command) async {
    step += 1;
    final id = command['id'] as String;
    final session = command['session'] as String;
    if (step == 1) {
      return [
        _result(
          id,
          session,
          'applied',
          change: null,
          value: _queuePageValue(
            revision: '1',
            total: '3',
            hasMore: true,
            rows: [_queuePageRow('1', '42')],
          ),
        ),
      ];
    }
    return [
      _result(
        id,
        session,
        'applied',
        change: null,
        value: _queuePageValue(
          revision: '2',
          total: '3',
          hasMore: false,
          rows: [_queuePageRow('2', '7'), _queuePageRow('3', '9')],
        ),
      ),
    ];
  });
  await _expectThrows<BridgeProtocolException>(
    () => changingRevision.queueListPaged(),
    'queue.page revision change mid-walk',
  );
  changingRevision.detach();
}

/// A host that predates `queue.page` answers `unknown_op`; the client falls
/// back to `queue.list`. Any other protocol error propagates.
Future<void> _queueListPagedUnknownOpFallback() async {
  var step = 0;
  final transport = _scriptedHost((command) async {
    step += 1;
    final id = command['id'] as String;
    final session = command['session'] as String;
    final op = command['op'] as String;
    if (step == 1) {
      _check(op == 'queue.page', 'first attempt uses queue.page');
      return [_errorLine(id, session, 'unknown_op')];
    }
    if (step == 2) {
      _check(op == 'queue.list', 'fallback delegates to queue.list');
      return [
        _result(
          id,
          session,
          'applied',
          change: null,
          value: <String, Object?>{
            'entries': [_queuePageRow('1', '42')],
            'selected': null,
            'active': null,
          },
        ),
      ];
    }
    throw StateError('unexpected step $step');
  });
  final client = BridgeClient(transport.exchange);
  await client.connect('6');
  await client.attach();

  final result = await client.queueListPaged();
  _check(result.entries.length == 1, 'queueListPaged fallback row count');
  _check(
    result.entries[0].trackId == '42',
    'queueListPaged fallback row content',
  );
  client.detach();

  // A non-unknown_op protocol error on the first page propagates.
  final otherError = _scriptedHost((command) async {
    final id = command['id'] as String;
    final session = command['session'] as String;
    return [_errorLine(id, session, 'not_ready')];
  });
  final strict = BridgeClient(otherError.exchange);
  await strict.connect('6');
  await strict.attach();
  final error = await _expectThrows<BridgeErrorException>(
    () => strict.queueListPaged(),
    'queueListPaged non-unknown_op error',
  );
  _check(error.code == 'not_ready', 'non-unknown_op error code preserved');
  strict.detach();
}

/// A walk whose row count disagrees with the announced total fails.
Future<void> _queueListPagedTotalMismatch() async {
  // Fewer rows than announced.
  final short = _scriptedHost((command) async {
    final id = command['id'] as String;
    final session = command['session'] as String;
    return [
      _result(
        id,
        session,
        'applied',
        change: null,
        value: _queuePageValue(
          revision: '1',
          total: '5',
          hasMore: false,
          rows: [_queuePageRow('1', '42')],
        ),
      ),
    ];
  });
  final shortClient = BridgeClient(short.exchange);
  await shortClient.connect('6');
  await shortClient.attach();
  await _expectThrows<BridgeProtocolException>(
    () => shortClient.queueListPaged(),
    'queueListPaged fewer rows than total',
  );
  shortClient.detach();

  // has_more past the announced total.
  var step = 0;
  final over = _scriptedHost((command) async {
    step += 1;
    final id = command['id'] as String;
    final session = command['session'] as String;
    if (step == 1) {
      return [
        _result(
          id,
          session,
          'applied',
          change: null,
          value: _queuePageValue(
            revision: '1',
            total: '1',
            hasMore: true,
            rows: [_queuePageRow('1', '42')],
          ),
        ),
      ];
    }
    throw StateError('walk should not continue past total');
  });
  final overClient = BridgeClient(over.exchange);
  await overClient.connect('6');
  await overClient.attach();
  await _expectThrows<BridgeProtocolException>(
    () => overClient.queueListPaged(),
    'queueListPaged has_more past total',
  );
  overClient.detach();
}

/// `playlistListPaged` walks multiple pages of playlist summaries.
Future<void> _playlistListPagedMultiPage() async {
  var step = 0;
  final transport = _scriptedHost((command) async {
    step += 1;
    final id = command['id'] as String;
    final session = command['session'] as String;
    final op = command['op'] as String;
    final args = command['args'] as Map<String, Object?>;
    if (op != 'playlist.directory_page') {
      throw StateError('unexpected op $op');
    }
    if (step == 1) {
      _check(
        _sameJson(args, {'start': '0', 'limit': '128'}),
        'playlist.directory_page first page args',
      );
      return [
        _result(
          id,
          session,
          'applied',
          change: null,
          value: _playlistDirectoryPageValue(
            revision: '2',
            total: '3',
            hasMore: true,
            rows: [
              _playlistSummaryRow('1', 'Alpha', '1', '0'),
              _playlistSummaryRow('2', 'Beta', '2', '5'),
            ],
          ),
        ),
      ];
    }
    if (step == 2) {
      _check(
        _sameJson(args, {'start': '2', 'limit': '128', 'revision': '2'}),
        'playlist.directory_page continuation args',
      );
      return [
        _result(
          id,
          session,
          'applied',
          change: null,
          value: _playlistDirectoryPageValue(
            revision: '2',
            total: '3',
            hasMore: false,
            rows: [_playlistSummaryRow('3', 'Gamma', '1', '12')],
          ),
        ),
      ];
    }
    throw StateError('unexpected step $step');
  });
  final client = BridgeClient(transport.exchange);
  await client.connect('6');
  await client.attach();

  final result = await client.playlistListPaged();
  _check(result.playlists.length == 3, 'playlistListPaged row count');
  _check(result.playlists[0].name == 'Alpha', 'playlistListPaged first name');
  _check(result.playlists[1].count == '5', 'playlistListPaged second count');
  _check(result.playlists[2].id == '3', 'playlistListPaged third id');
  client.detach();
}

/// A `stale_revision` refusal on a continuation propagates.
Future<void> _playlistListPagedStaleRevision() async {
  var step = 0;
  final transport = _scriptedHost((command) async {
    step += 1;
    final id = command['id'] as String;
    final session = command['session'] as String;
    if (step == 1) {
      return [
        _result(
          id,
          session,
          'applied',
          change: null,
          value: _playlistDirectoryPageValue(
            revision: '1',
            total: '3',
            hasMore: true,
            rows: [_playlistSummaryRow('1', 'Alpha', '1', '0')],
          ),
        ),
      ];
    }
    return [_result(id, session, 'refused', refusal: 'stale_revision')];
  });
  final client = BridgeClient(transport.exchange);
  await client.connect('6');
  await client.attach();

  final refusal = await _expectThrows<BridgeRefusedException>(
    () => client.playlistListPaged(),
    'playlistListPaged stale revision',
  );
  _check(refusal.refusal == 'stale_revision', 'stale_revision refusal code');
  client.detach();
}

/// Duplicate playlist ids across pages fail the walk.
Future<void> _playlistListPagedDuplicates() async {
  var step = 0;
  final transport = _scriptedHost((command) async {
    step += 1;
    final id = command['id'] as String;
    final session = command['session'] as String;
    if (step == 1) {
      return [
        _result(
          id,
          session,
          'applied',
          change: null,
          value: _playlistDirectoryPageValue(
            revision: '1',
            total: '3',
            hasMore: true,
            rows: [_playlistSummaryRow('1', 'Alpha', '1', '0')],
          ),
        ),
      ];
    }
    return [
      _result(
        id,
        session,
        'applied',
        change: null,
        value: _playlistDirectoryPageValue(
          revision: '1',
          total: '3',
          hasMore: false,
          rows: [
            _playlistSummaryRow('1', 'Alpha', '1', '0'),
            _playlistSummaryRow('2', 'Beta', '1', '0'),
          ],
        ),
      ),
    ];
  });
  final client = BridgeClient(transport.exchange);
  await client.connect('6');
  await client.attach();

  await _expectThrows<BridgeProtocolException>(
    () => client.playlistListPaged(),
    'playlistListPaged duplicate playlist id',
  );
  client.detach();
}

/// Malformed `playlist.directory_page` replies fail the request.
Future<void> _playlistListPagedMalformed() async {
  // Rows with bad field types.
  final badRows = _scriptedHost((command) async {
    final id = command['id'] as String;
    final session = command['session'] as String;
    return [
      _result(
        id,
        session,
        'applied',
        change: null,
        value: _playlistDirectoryPageValue(
          revision: '1',
          total: '1',
          hasMore: false,
          rows: [
            <String, Object?>{
              'id': '1',
              'name': 'Alpha',
              'revision': 1,
              'count': '0',
            },
          ],
        ),
      ),
    ];
  });
  final client = BridgeClient(badRows.exchange);
  await client.connect('6');
  await client.attach();
  await _expectThrows<BridgeProtocolException>(
    () => client.playlistListPaged(),
    'playlist.directory_page non-string row revision',
  );
  client.detach();
}

/// `unknown_op` on the first page falls back to `playlist.list`.
Future<void> _playlistListPagedUnknownOpFallback() async {
  var step = 0;
  final transport = _scriptedHost((command) async {
    step += 1;
    final id = command['id'] as String;
    final session = command['session'] as String;
    final op = command['op'] as String;
    if (step == 1) {
      _check(
        op == 'playlist.directory_page',
        'first attempt uses directory_page',
      );
      return [_errorLine(id, session, 'unknown_op')];
    }
    _check(op == 'playlist.list', 'fallback delegates to playlist.list');
    return [
      _result(
        id,
        session,
        'applied',
        change: null,
        value: <String, Object?>{
          'playlists': [_playlistSummaryRow('1', 'Alpha', '1', '0')],
        },
      ),
    ];
  });
  final client = BridgeClient(transport.exchange);
  await client.connect('6');
  await client.attach();

  final result = await client.playlistListPaged();
  _check(result.playlists.length == 1, 'playlistListPaged fallback count');
  client.detach();
}

/// `bookmarkListPaged` walks multiple pages of bookmark rows.
Future<void> _bookmarkListPagedMultiPage() async {
  var step = 0;
  final transport = _scriptedHost((command) async {
    step += 1;
    final id = command['id'] as String;
    final session = command['session'] as String;
    final op = command['op'] as String;
    final args = command['args'] as Map<String, Object?>;
    if (op != 'bookmark.page') throw StateError('unexpected op $op');
    if (step == 1) {
      _check(
        _sameJson(args, {'start': '0', 'limit': '128'}),
        'bookmark.page first page args',
      );
      return [
        _result(
          id,
          session,
          'applied',
          change: null,
          value: _bookmarkPageValue(
            revision: '3',
            total: '3',
            hasMore: true,
            rows: [
              _bookmarkPageRowPage('1', 'One', '7', '4'),
              _bookmarkPageRowPassage('2', 'Two', '7', '2', '14'),
            ],
          ),
        ),
      ];
    }
    if (step == 2) {
      _check(
        _sameJson(args, {'start': '2', 'limit': '128', 'revision': '3'}),
        'bookmark.page continuation args',
      );
      return [
        _result(
          id,
          session,
          'applied',
          change: null,
          value: _bookmarkPageValue(
            revision: '3',
            total: '3',
            hasMore: false,
            rows: [_bookmarkPageRowPage('3', 'Three', '8', '9', layout: '40')],
          ),
        ),
      ];
    }
    throw StateError('unexpected step $step');
  });
  final client = BridgeClient(transport.exchange);
  await client.connect('6');
  await client.attach();

  final result = await client.bookmarkListPaged();
  _check(result.bookmarks.length == 3, 'bookmarkListPaged row count');
  _check(result.bookmarks[0].isPage, 'bookmarkListPaged first is page');
  _check(result.bookmarks[1].isPassage, 'bookmarkListPaged second is passage');
  _check(
    result.bookmarks[2].layout == '40',
    'bookmarkListPaged layout preserved',
  );
  client.detach();
}

/// `bookmarkListPaged(edition: ...)` carries the filter on every page and
/// validates each row against it.
Future<void> _bookmarkListPagedEditionFilter() async {
  var step = 0;
  final transport = _scriptedHost((command) async {
    step += 1;
    final id = command['id'] as String;
    final session = command['session'] as String;
    final op = command['op'] as String;
    final args = command['args'] as Map<String, Object?>;
    if (op != 'bookmark.page') throw StateError('unexpected op $op');
    if (step == 1) {
      _check(
        _sameJson(args, {'start': '0', 'limit': '128', 'edition': '7'}),
        'bookmark.page edition filter on first page',
      );
      return [
        _result(
          id,
          session,
          'applied',
          change: null,
          value: _bookmarkPageValue(
            revision: '2',
            total: '2',
            hasMore: true,
            rows: [_bookmarkPageRowPage('1', 'One', '7', '4')],
          ),
        ),
      ];
    }
    _check(
      _sameJson(args, {
        'start': '1',
        'limit': '128',
        'revision': '2',
        'edition': '7',
      }),
      'bookmark.page edition filter on continuation',
    );
    return [
      _result(
        id,
        session,
        'applied',
        change: null,
        value: _bookmarkPageValue(
          revision: '2',
          total: '2',
          hasMore: false,
          rows: [_bookmarkPageRowPassage('2', 'Two', '7', '2', '14')],
        ),
      ),
    ];
  });
  final client = BridgeClient(transport.exchange);
  await client.connect('6');
  await client.attach();

  final result = await client.bookmarkListPaged(edition: '7');
  _check(result.bookmarks.length == 2, 'bookmarkListPaged filtered count');
  _check(
    result.bookmarks.every((row) => row.edition == '7'),
    'bookmarkListPaged all rows match the filter',
  );
  client.detach();

  // A row that violates the edition filter fails the request.
  final badFilter = _scriptedHost((command) async {
    final id = command['id'] as String;
    final session = command['session'] as String;
    return [
      _result(
        id,
        session,
        'applied',
        change: null,
        value: _bookmarkPageValue(
          revision: '1',
          total: '1',
          hasMore: false,
          rows: [_bookmarkPageRowPage('1', 'One', '8', '4')],
        ),
      ),
    ];
  });
  final strict = BridgeClient(badFilter.exchange);
  await strict.connect('6');
  await strict.attach();
  await _expectThrows<BridgeProtocolException>(
    () => strict.bookmarkListPaged(edition: '7'),
    'bookmarkListPaged row violating the edition filter',
  );
  strict.detach();
}

/// A `stale_revision` refusal on a continuation propagates.
Future<void> _bookmarkListPagedStaleRevision() async {
  var step = 0;
  final transport = _scriptedHost((command) async {
    step += 1;
    final id = command['id'] as String;
    final session = command['session'] as String;
    if (step == 1) {
      return [
        _result(
          id,
          session,
          'applied',
          change: null,
          value: _bookmarkPageValue(
            revision: '1',
            total: '2',
            hasMore: true,
            rows: [_bookmarkPageRowPage('1', 'One', '7', '4')],
          ),
        ),
      ];
    }
    return [_result(id, session, 'refused', refusal: 'stale_revision')];
  });
  final client = BridgeClient(transport.exchange);
  await client.connect('6');
  await client.attach();

  await _expectThrows<BridgeRefusedException>(
    () => client.bookmarkListPaged(),
    'bookmarkListPaged stale revision',
  );
  client.detach();
}

/// Duplicate bookmark ids across pages fail the walk.
Future<void> _bookmarkListPagedDuplicates() async {
  var step = 0;
  final transport = _scriptedHost((command) async {
    step += 1;
    final id = command['id'] as String;
    final session = command['session'] as String;
    if (step == 1) {
      return [
        _result(
          id,
          session,
          'applied',
          change: null,
          value: _bookmarkPageValue(
            revision: '1',
            total: '2',
            hasMore: true,
            rows: [_bookmarkPageRowPage('1', 'One', '7', '4')],
          ),
        ),
      ];
    }
    return [
      _result(
        id,
        session,
        'applied',
        change: null,
        value: _bookmarkPageValue(
          revision: '1',
          total: '2',
          hasMore: false,
          rows: [_bookmarkPageRowPage('1', 'One', '7', '4')],
        ),
      ),
    ];
  });
  final client = BridgeClient(transport.exchange);
  await client.connect('6');
  await client.attach();

  await _expectThrows<BridgeProtocolException>(
    () => client.bookmarkListPaged(),
    'bookmarkListPaged duplicate bookmark id',
  );
  client.detach();
}

/// Malformed `bookmark.page` replies fail the request.
Future<void> _bookmarkListPagedMalformed() async {
  // A page row carrying passage fields.
  final badRow = _scriptedHost((command) async {
    final id = command['id'] as String;
    final session = command['session'] as String;
    return [
      _result(
        id,
        session,
        'applied',
        change: null,
        value: _bookmarkPageValue(
          revision: '1',
          total: '1',
          hasMore: false,
          rows: [
            <String, Object?>{
              'id': '1',
              'name': 'Bad',
              'edition': '7',
              'kind': 'page',
              'page': '4',
              'section': '2',
            },
          ],
        ),
      ),
    ];
  });
  final client = BridgeClient(badRow.exchange);
  await client.connect('6');
  await client.attach();
  await _expectThrows<BridgeProtocolException>(
    () => client.bookmarkListPaged(),
    'bookmark.page row mixing page and section',
  );
  client.detach();
}

/// `unknown_op` on the first page falls back to `bookmark.list`.
Future<void> _bookmarkListPagedUnknownOpFallback() async {
  var step = 0;
  final transport = _scriptedHost((command) async {
    step += 1;
    final id = command['id'] as String;
    final session = command['session'] as String;
    final op = command['op'] as String;
    if (step == 1) {
      _check(op == 'bookmark.page', 'first attempt uses bookmark.page');
      return [_errorLine(id, session, 'unknown_op')];
    }
    _check(op == 'bookmark.list', 'fallback delegates to bookmark.list');
    return [
      _result(
        id,
        session,
        'applied',
        change: null,
        value: <String, Object?>{
          'bookmarks': [_bookmarkPageRowPage('1', 'One', '7', '4')],
        },
      ),
    ];
  });
  final client = BridgeClient(transport.exchange);
  await client.connect('6');
  await client.attach();

  final result = await client.bookmarkListPaged();
  _check(result.bookmarks.length == 1, 'bookmarkListPaged fallback count');
  client.detach();
}

/// The wire decoder accepts a well-formed `queue.page` value, with and
/// without includeMode, and rejects malformed shapes.
void _wireQueuePageValue() {
  const head =
      '{"v":1,"kind":"result","id":"10","session":"6","status":"applied","change":null,"value":';

  final plain = decodeReply(
    '${head}{"revision":"3","total":"3","has_more":true,'
    '"rows":[{"entry":{"session":"6","serial":"1"},"track_id":"42"}],'
    '"selected":null,"active":null}}',
  );
  final plainValue = _object(plain['value']);
  _check(plainValue['revision'] == '3', 'wire queue.page revision');
  _check(plainValue['has_more'] == true, 'wire queue.page has_more');
  _check(!plainValue.containsKey('shuffle'), 'wire queue.page no shuffle');

  final withMode = decodeReply(
    '${head}{"revision":"3","total":"3","has_more":false,"rows":[],'
    '"selected":null,"active":null,"shuffle":true,"repeat":"all"}}',
  );
  final modeValue = _object(withMode['value']);
  _check(modeValue['shuffle'] == true, 'wire queue.page shuffle');
  _check(modeValue['repeat'] == 'all', 'wire queue.page repeat');

  _expectSyncThrow<FormatException>(
    () => decodeReply(
      '${head}{"revision":"3","total":"3","has_more":true,"rows":[],'
      '"selected":null}}',
    ),
    'wire queue.page missing active',
  );
  _expectSyncThrow<FormatException>(
    () => decodeReply(
      '${head}{"revision":"3","total":"3","has_more":"yes","rows":[],'
      '"selected":null,"active":null}}',
    ),
    'wire queue.page non-boolean has_more',
  );
  _expectSyncThrow<FormatException>(
    () => decodeReply(
      '${head}{"revision":"03","total":"3","has_more":false,"rows":[],'
      '"selected":null,"active":null}}',
    ),
    'wire queue.page non-canonical revision',
  );
  _expectSyncThrow<FormatException>(
    () => decodeReply(
      '${head}{"revision":"3","total":"3","has_more":false,"rows":[],'
      '"selected":null,"active":null,"repeat":"sometimes"}}',
    ),
    'wire queue.page unsupported repeat mode',
  );
  _expectSyncThrow<FormatException>(
    () => decodeReply(
      '${head}{"revision":"3","total":"3","has_more":false,'
      '"rows":[{"entry":{"session":"6","serial":"1"},"track_id":"42","extra":1}],'
      '"selected":null,"active":null}}',
    ),
    'wire queue.page unknown row field',
  );
}

/// The wire decoder accepts a well-formed `playlist.directory_page` value and
/// rejects malformed shapes.
void _wirePlaylistDirectoryPageValue() {
  const head =
      '{"v":1,"kind":"result","id":"11","session":"6","status":"applied","change":null,"value":';

  final ok = decodeReply(
    '${head}{"revision":"2","total":"2","has_more":false,'
    '"rows":[{"id":"1","name":"Alpha","revision":"1","count":"0"}]}}',
  );
  final value = _object(ok['value']);
  _check(value['revision'] == '2', 'wire directory_page revision');
  final rows = value['rows'] as List;
  _check(_object(rows[0])['name'] == 'Alpha', 'wire directory_page row name');

  _expectSyncThrow<FormatException>(
    () => decodeReply(
      '${head}{"revision":"2","total":"2","has_more":false,'
      '"rows":[{"id":"1","name":"Alpha","revision":"1"}]}}',
    ),
    'wire directory_page row missing count',
  );
  _expectSyncThrow<FormatException>(
    () => decodeReply(
      '${head}{"revision":"2","total":"2","has_more":false,'
      '"rows":[{"id":"1","name":"Alpha","revision":"1","count":"0","extra":1}]}}',
    ),
    'wire directory_page row unknown field',
  );
}

/// The wire decoder accepts a well-formed `bookmark.page` value with rows
/// identical to `bookmark.list` and rejects malformed shapes.
void _wireBookmarkPageValue() {
  const head =
      '{"v":1,"kind":"result","id":"12","session":"6","status":"applied","change":null,"value":';

  final ok = decodeReply(
    '${head}{"revision":"3","total":"2","has_more":false,'
    '"rows":[{"id":"1","name":"One","edition":"7","kind":"page","page":"4"},'
    '{"id":"2","name":"Two","edition":"7","kind":"passage","section":"2","offset":"14"}]}}',
  );
  final value = _object(ok['value']);
  _check(value['revision'] == '3', 'wire bookmark.page revision');
  final rows = value['rows'] as List;
  _check(rows.length == 2, 'wire bookmark.page row count');
  _check(_object(rows[0])['kind'] == 'page', 'wire bookmark.page page row');
  _check(
    _object(rows[1])['kind'] == 'passage',
    'wire bookmark.page passage row',
  );

  _expectSyncThrow<FormatException>(
    () => decodeReply(
      '${head}{"revision":"3","total":"1","has_more":false,'
      '"rows":[{"id":"1","name":"One","edition":"7","kind":"page","page":"4","layout":"0"}]}}',
    ),
    'wire bookmark.page explicit zero layout',
  );
  _expectSyncThrow<FormatException>(
    () => decodeReply(
      '${head}{"revision":"3","total":"1","has_more":false,'
      '"rows":[{"id":"1","name":"One","edition":"7","kind":"unknown"}]}}',
    ),
    'wire bookmark.page unknown kind',
  );
}

/// The wire decoder distinguishes the three revisioned page shapes
/// (library.saved_page, playlist.directory_page, bookmark.page) by row shape
/// and still routes queue.page by its selected/active keys.
void _wireRevisionedRowsDispatch() {
  const head =
      '{"v":1,"kind":"result","id":"13","session":"6","status":"applied","change":null,"value":';

  // library.saved_page: rows carry item/favorite.
  final saved = decodeReply(
    '${head}{"revision":"1","total":"1","has_more":false,'
    '"rows":[{"item":{"kind":"track","id":"42"},"favorite":true}]}}',
  );
  final savedRows = _object(saved['value'])['rows'] as List;
  _check(
    _object(savedRows[0]).containsKey('item'),
    'saved_page rows keep item shape',
  );

  // playlist.directory_page: rows carry id/name/revision/count.
  final dir = decodeReply(
    '${head}{"revision":"1","total":"1","has_more":false,'
    '"rows":[{"id":"1","name":"Alpha","revision":"1","count":"0"}]}}',
  );
  final dirRows = _object(dir['value'])['rows'] as List;
  _check(
    _object(dirRows[0]).containsKey('count'),
    'directory_page rows keep count shape',
  );

  // bookmark.page: rows carry id/name/edition/kind.
  final bm = decodeReply(
    '${head}{"revision":"1","total":"1","has_more":false,'
    '"rows":[{"id":"1","name":"One","edition":"7","kind":"page","page":"4"}]}}',
  );
  final bmRows = _object(bm['value'])['rows'] as List;
  _check(
    _object(bmRows[0]).containsKey('edition'),
    'bookmark.page rows keep edition shape',
  );

  // Empty rows are ambiguous across the three shapes; all validate.
  final empty = decodeReply(
    '${head}{"revision":"0","total":"0","has_more":false,"rows":[]}}',
  );
  _check(
    (_object(empty['value'])['rows'] as List).isEmpty,
    'empty revisioned rows validate',
  );

  // queue.page is distinguished by selected/active, not by row shape.
  final queue = decodeReply(
    '${head}{"revision":"1","total":"1","has_more":false,'
    '"rows":[{"entry":{"session":"6","serial":"1"},"track_id":"42"}],'
    '"selected":null,"active":null}}',
  );
  _check(
    _object(queue['value']).containsKey('selected'),
    'queue.page keeps selected key',
  );

  // A revisioned value whose rows match no known shape fails.
  _expectSyncThrow<FormatException>(
    () => decodeReply(
      '${head}{"revision":"1","total":"1","has_more":false,'
      '"rows":[{"unknown":"shape"}]}}',
    ),
    'revisioned rows with unknown shape fail',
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
