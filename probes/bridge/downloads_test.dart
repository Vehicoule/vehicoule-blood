import 'dart:async';
import 'dart:convert';

import 'client.dart';
import 'wire.dart';

// Controlled-transport tests for the API v1 download.* ops in the reusable
// v1 client and the strict wire decoder: every op's exact command JSON and
// reply parsing, all phases and error names, list pagination and revision
// fencing, every refusal code, malformed replies for each value shape,
// kind:"download" event validation and delivery, noop replies, attach
// gating and argument validation. Mirrors app/wire_downloads.blood. Pure
// Dart with a scripted transport; no native bridge and no real downloads.
// Run with: dart probes/bridge/downloads_test.dart

var _checks = 0;

void _check(bool condition, String label) {
  _checks += 1;
  if (!condition) throw StateError('check failed: $label');
}

Future<void> main() async {
  await _startDownload();
  await _retryDownload();
  await _listDownloads();
  await _pauseResume();
  await _cancelRemove();
  await _pumpEvents();
  await _restoreDownload();
  await _phasesAndErrors();
  await _listPaginationAndRevision();
  await _refusals();
  await _errorPropagation();
  await _malformedStartReplies();
  await _malformedListReplies();
  await _malformedPauseReplies();
  await _malformedCancelRemoveReplies();
  await _malformedPumpReplies();
  await _malformedRestoreReplies();
  await _malformedEvents();
  await _eventDelivery();
  await _attachGating();
  await _argumentValidation();
  _wireShapeValidation();
  print('downloads tests passed ($_checks checks)');
}

bool _sameJson(Object? a, Object? b) {
  if (a is Map && b is Map) {
    if (a.length != b.length) return false;
    for (final key in a.keys) {
      if (!b.containsKey(key) || !_sameJson(a[key], b[key])) return false;
    }
    return true;
  }
  if (a is List && b is List) {
    if (a.length != b.length) return false;
    for (var i = 0; i < a.length; i++) {
      if (!_sameJson(a[i], b[i])) return false;
    }
    return true;
  }
  return a == b;
}

/// A fake transport that records every raw and decoded command and hands each
/// decoded command to [handler], which scripts the response lines or failure.
class FakeTransport {
  FakeTransport(this.handler);

  final Future<List<String>> Function(Map<String, Object?> command) handler;
  final List<Map<String, Object?>> sent = <Map<String, Object?>>[];
  final List<String> rawSent = <String>[];

  Future<List<String>> exchange(String command) {
    rawSent.add(command);
    final decoded = jsonDecode(command);
    if (decoded is! Map) throw StateError('command is not an object');
    final map = decoded.cast<String, Object?>();
    sent.add(map);
    return handler(map);
  }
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

Map<String, Object?> _attachValue(String session, String generation) {
  return <String, Object?>{
    'client': <String, Object?>{'session': session, 'generation': generation},
    'active': null,
    'playing': null,
    'favorite': false,
  };
}

/// A host that answers hello and attach immediately on [session] with
/// [generation] and delegates every other operation to [onOther].
FakeTransport _scriptedHost(
  Future<List<String>> Function(Map<String, Object?> command) onOther, {
  String session = '6',
  String generation = '1',
}) {
  return FakeTransport((command) async {
    final id = command['id'] as String;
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
          value: _attachValue(session, generation),
        ),
      ];
    }
    return onOther(command);
  });
}

Future<BridgeClient> _connected(
  FakeTransport transport, {
  String session = '6',
}) async {
  final client = BridgeClient(transport.exchange);
  await client.connect(session);
  await client.attach();
  return client;
}

// --- Download value and event builders (mirror app/wire_downloads.blood) ---

Map<String, Object?> _attempt(String job, String serial) =>
    <String, Object?>{'job': job, 'serial': serial};

Map<String, Object?> _startValue(
  String job,
  String sourceId,
  String serial,
  String phase,
) => <String, Object?>{
  'job': job,
  'source_id': sourceId,
  'attempt': _attempt(job, serial),
  'phase': phase,
};

Map<String, Object?> _row(
  String job,
  String sourceId,
  String itemId,
  String phase,
  String bytes, {
  String? serial,
  String? error,
}) => <String, Object?>{
  'job': job,
  'source_id': sourceId,
  'item': <String, Object?>{'kind': 'track', 'id': itemId},
  'phase': phase,
  'bytes': bytes,
  if (serial != null) 'attempt': _attempt(job, serial),
  if (error != null) 'error': error,
};

Map<String, Object?> _listValue(
  String revision,
  String total,
  bool hasMore,
  List<Object?> rows,
) => <String, Object?>{
  'revision': revision,
  'total': total,
  'has_more': hasMore,
  'rows': rows,
};

Map<String, Object?> _pauseValue(String job, String phase, String serial) =>
    <String, Object?>{
      'job': job,
      'phase': phase,
      'attempt': _attempt(job, serial),
    };

Map<String, Object?> _jobPhaseValue(String job, String phase) =>
    <String, Object?>{'job': job, 'phase': phase};

Map<String, Object?> _pumpValue(
  String job,
  String phase,
  String bytes, {
  String? error,
}) => <String, Object?>{
  'job': job,
  'phase': phase,
  'bytes': bytes,
  if (error != null) 'error': error,
};

Map<String, Object?> _restoreValue(String job, String sourceId) =>
    <String, Object?>{'job': job, 'source_id': sourceId, 'phase': 'published'};

Map<String, Object?> _downloadChange(String job, String phase, String itemId) =>
    <String, Object?>{
      'kind': 'download',
      'job': job,
      'phase': phase,
      'item': <String, Object?>{'kind': 'track', 'id': itemId},
    };

Map<String, Object?> _argsOf(Map<String, Object?> command) =>
    (command['args'] as Map).cast<String, Object?>();

void _checkEnvelope(Map<String, Object?> command, String op) {
  _check(command.length == 7, '$op envelope key count');
  _check(command['v'] == 1, '$op envelope v');
  _check(command['kind'] == 'command', '$op envelope kind');
  _check(command['session'] == '6', '$op envelope session');
  _check(
    _sameJson(command['client'], <String, Object?>{
      'session': '6',
      'generation': '1',
    }),
    '$op envelope client',
  );
  _check(command['op'] == op, '$op envelope op');
  _check((command['id'] as String).isNotEmpty, '$op envelope id');
}

/// Subscribes to [client.events] and records every delivered event; [next]
/// must be called before the op that produces the awaited event.
class _EventTap {
  _EventTap(BridgeClient client) {
    client.events.listen((event) {
      events.add(event);
      if (_waiters.isNotEmpty) _waiters.removeAt(0).complete(event);
    });
  }

  final List<BridgeEvent> events = <BridgeEvent>[];
  final List<Completer<BridgeEvent>> _waiters = <Completer<BridgeEvent>>[];

  Future<BridgeEvent> next() {
    final completer = Completer<BridgeEvent>();
    _waiters.add(completer);
    return completer.future.timeout(const Duration(seconds: 5));
  }
}

Future<void> _flushEvents() => Future<void>.delayed(Duration.zero);

// ---------------------------------------------------------------------------
// Command shapes and reply parsing, one group per op
// ---------------------------------------------------------------------------

Future<void> _startDownload() async {
  var calls = 0;
  var seq = 0;
  final transport = _scriptedHost((command) async {
    if (command['op'] != 'download.start') {
      throw StateError('unexpected op ${command['op']}');
    }
    calls += 1;
    final id = command['id'] as String;
    if (calls == 1) {
      seq += 1;
      return [
        _result(
          id,
          '6',
          'applied',
          change: null,
          value: _startValue('11', '101', '1', 'active'),
        ),
        _eventLine('6', '$seq', _downloadChange('11', 'started', '42')),
      ];
    }
    // Idempotent repeat: same identities read back, no event.
    return [
      _result(
        id,
        '6',
        'applied',
        change: null,
        value: _startValue('11', '101', '1', 'active'),
      ),
    ];
  });
  final client = await _connected(transport);
  final tap = _EventTap(client);
  final eventFuture = tap.next();
  final result = await client.startDownload(
    '11',
    '101',
    ItemRef('track', '42'),
    '7',
    '8',
  );
  final command = transport.sent.last;
  _checkEnvelope(command, 'download.start');
  _check(
    _sameJson(_argsOf(command), <String, Object?>{
      'job': '11',
      'source_id': '101',
      'item': <String, Object?>{'kind': 'track', 'id': '42'},
      'plugin_id': '7',
      'provider_id': '8',
    }),
    'download.start args',
  );
  _check(result.job == '11', 'start result job');
  _check(result.sourceId == '101', 'start result sourceId');
  _check(result.attempt == DownloadAttemptRef('11', '1'), 'start attempt');
  _check(result.phase == DownloadPhase.active, 'start phase');
  _check(
    result.toString().contains('DownloadStartResult'),
    'start result toString',
  );
  final event = await eventFuture;
  _check(event.seq == '1', 'started event seq');
  _check(
    _sameJson(event.change, _downloadChange('11', 'started', '42')),
    'started event change',
  );
  _check(tap.events.length == 1, 'one started event delivered');

  final repeat = await client.startDownload(
    '11',
    '101',
    ItemRef('track', '42'),
    '7',
    '8',
  );
  _check(repeat.phase == 'active', 'repeat reads back the phase');
  _check(repeat.attempt.serial == '1', 'repeat reads back the attempt');
  await _flushEvents();
  _check(tap.events.length == 1, 'repeat emits no event');
  client.detach();
}

Future<void> _retryDownload() async {
  var seq = 0;
  final transport = _scriptedHost((command) async {
    if (command['op'] != 'download.retry') {
      throw StateError('unexpected op ${command['op']}');
    }
    seq += 1;
    final id = command['id'] as String;
    return [
      _result(
        id,
        '6',
        'applied',
        change: null,
        value: _startValue('11', '101', '2', 'active'),
      ),
      _eventLine('6', '$seq', _downloadChange('11', 'started', '42')),
    ];
  });
  final client = await _connected(transport);
  final tap = _EventTap(client);
  final eventFuture = tap.next();
  final result = await client.retryDownload('11', '101');
  final command = transport.sent.last;
  _checkEnvelope(command, 'download.retry');
  _check(
    _sameJson(_argsOf(command), <String, Object?>{
      'job': '11',
      'source_id': '101',
    }),
    'download.retry args carry exactly job and source_id',
  );
  _check(result.job == '11' && result.sourceId == '101', 'retry identities');
  _check(result.attempt == DownloadAttemptRef('11', '2'), 'retry fresh serial');
  _check(result.phase == 'active', 'retry phase');
  final event = await eventFuture;
  _check(
    _sameJson(event.change, _downloadChange('11', 'started', '42')),
    'retry started event',
  );
  client.detach();
}

Future<void> _listDownloads() async {
  final transport = _scriptedHost((command) async {
    if (command['op'] != 'download.list') {
      throw StateError('unexpected op ${command['op']}');
    }
    final id = command['id'] as String;
    return [
      _result(
        id,
        '6',
        'applied',
        change: null,
        value: _listValue('3', '2', true, [
          _row('11', '101', '42', 'active', '512', serial: '1'),
          _row(
            '12',
            '102',
            '43',
            'failed',
            '1024',
            serial: '2',
            error: 'transfer',
          ),
        ]),
      ),
    ];
  });
  final client = await _connected(transport);
  final result = await client.listDownloads('0', '10');
  final command = transport.sent.last;
  _checkEnvelope(command, 'download.list');
  _check(
    _sameJson(_argsOf(command), <String, Object?>{
      'start': '0',
      'limit': '10',
    }),
    'download.list args without revision',
  );
  _check(result.revision == '3', 'list revision');
  _check(result.total == '2', 'list total');
  _check(result.hasMore, 'list hasMore');
  _check(result.rows.length == 2, 'list row count');
  final first = result.rows[0];
  _check(first.job == '11' && first.sourceId == '101', 'row identities');
  _check(first.item.kind == 'track' && first.item.id == '42', 'row item');
  _check(first.phase == 'active' && first.bytes == '512', 'row phase/bytes');
  _check(first.attempt == DownloadAttemptRef('11', '1'), 'row attempt');
  _check(first.error == null, 'row error absent');
  final second = result.rows[1];
  _check(second.phase == 'failed', 'failed row phase');
  _check(second.error == 'transfer', 'failed row error');
  _check(second.attempt == DownloadAttemptRef('12', '2'), 'failed row attempt');
  _check(
    first == DownloadJobRow(
      job: '11',
      sourceId: '101',
      item: ItemRef('track', '42'),
      phase: 'active',
      bytes: '512',
      attempt: DownloadAttemptRef('11', '1'),
    ),
    'row equality',
  );
  _check(first.toString().contains('DownloadJobRow'), 'row toString');
  client.detach();
}

Future<void> _pauseResume() async {
  final transport = _scriptedHost((command) async {
    final id = command['id'] as String;
    final op = command['op'] as String;
    final args = _argsOf(command);
    final job = args['job'] as String;
    switch (op) {
      case 'download.pause':
        return [
          _result(
            id,
            '6',
            'applied',
            change: null,
            value: _pauseValue(job, 'paused', '1'),
          ),
        ];
      case 'download.resume':
        return [
          _result(
            id,
            '6',
            'applied',
            change: null,
            value: _pauseValue(job, 'active', '2'),
          ),
        ];
      default:
        throw StateError('unexpected op $op');
    }
  });
  final client = await _connected(transport);
  final attempt = DownloadAttemptRef('11', '1');
  final paused = await client.pauseDownload('11', '101', attempt);
  final pauseCommand = transport.sent.last;
  _checkEnvelope(pauseCommand, 'download.pause');
  _check(
    _sameJson(_argsOf(pauseCommand), <String, Object?>{
      'job': '11',
      'source_id': '101',
      'attempt': <String, Object?>{'job': '11', 'serial': '1'},
    }),
    'download.pause ticket args',
  );
  _check(paused.changed, 'pause changed');
  _check(paused.job == '11' && paused.phase == 'paused', 'pause state');
  _check(paused.attempt == DownloadAttemptRef('11', '1'), 'pause attempt');

  final resumed = await client.resumeDownload('11', '101', attempt);
  final resumeCommand = transport.sent.last;
  _checkEnvelope(resumeCommand, 'download.resume');
  _check(
    _sameJson(_argsOf(resumeCommand), _argsOf(pauseCommand)),
    'download.resume carries the same ticket args',
  );
  _check(resumed.changed, 'resume changed');
  _check(resumed.phase == 'active', 'resume phase');
  _check(
    resumed.attempt == DownloadAttemptRef('11', '2'),
    'resume mints a fresh serial',
  );
  _check(
    resumed.toString().contains('DownloadJobState'),
    'job state toString',
  );
  client.detach();
}

Future<void> _cancelRemove() async {
  var seq = 0;
  final transport = _scriptedHost((command) async {
    final id = command['id'] as String;
    final op = command['op'] as String;
    final args = _argsOf(command);
    final job = args['job'] as String;
    switch (op) {
      case 'download.cancel':
        seq += 1;
        return [
          _result(
            id,
            '6',
            'applied',
            change: null,
            value: _jobPhaseValue(job, 'cancelled'),
          ),
          _eventLine('6', '$seq', _downloadChange(job, 'cancelled', '42')),
        ];
      case 'download.remove':
        seq += 1;
        return [
          _result(
            id,
            '6',
            'applied',
            change: null,
            value: _jobPhaseValue(job, 'revoked'),
          ),
          _eventLine('6', '$seq', _downloadChange(job, 'revoked', '42')),
        ];
      default:
        throw StateError('unexpected op $op');
    }
  });
  final client = await _connected(transport);
  final tap = _EventTap(client);
  final attempt = DownloadAttemptRef('11', '1');

  final cancelEvent = tap.next();
  final cancelled = await client.cancelDownload('11', '101', attempt);
  final cancelCommand = transport.sent.last;
  _checkEnvelope(cancelCommand, 'download.cancel');
  _check(
    _sameJson(_argsOf(cancelCommand), <String, Object?>{
      'job': '11',
      'source_id': '101',
      'attempt': <String, Object?>{'job': '11', 'serial': '1'},
    }),
    'download.cancel ticket args',
  );
  _check(cancelled.changed, 'cancel changed');
  _check(
    cancelled.job == '11' && cancelled.phase == 'cancelled',
    'cancel state',
  );
  _check(cancelled.attempt == null, 'cancel carries no attempt');
  final cancelEv = await cancelEvent;
  _check(
    _sameJson(cancelEv.change, _downloadChange('11', 'cancelled', '42')),
    'cancelled event delivered',
  );

  final removeEvent = tap.next();
  final removed = await client.removeDownload('11', '101', attempt);
  final removeCommand = transport.sent.last;
  _checkEnvelope(removeCommand, 'download.remove');
  _check(
    _sameJson(_argsOf(removeCommand), _argsOf(cancelCommand)),
    'download.remove carries the same ticket args',
  );
  _check(removed.changed, 'remove changed');
  _check(removed.phase == 'revoked', 'remove phase');
  final removeEv = await removeEvent;
  _check(
    _sameJson(removeEv.change, _downloadChange('11', 'revoked', '42')),
    'revoked event delivered',
  );
  client.detach();
}

Future<void> _pumpEvents() async {
  var seq = 0;
  final transport = _scriptedHost((command) async {
    final id = command['id'] as String;
    final op = command['op'] as String;
    if (op != 'download.event') throw StateError('unexpected op $op');
    final args = _argsOf(command);
    final event = args['event'] as String;
    final serial =
        (args['attempt'] as Map).cast<String, Object?>()['serial'] as String;
    if (serial != '1') {
      // Stale or foreign pump events are silent noops: no value.
      return [_result(id, '6', 'applied', change: null)];
    }
    switch (event) {
      case 'progress':
        return [
          _result(
            id,
            '6',
            'applied',
            change: null,
            value: _pumpValue('11', 'active', args['bytes'] as String),
          ),
        ];
      case 'verified':
        seq += 1;
        return [
          _result(
            id,
            '6',
            'applied',
            change: null,
            value: _pumpValue('11', 'published', '1024'),
          ),
          _eventLine('6', '$seq', _downloadChange('11', 'published', '42')),
        ];
      case 'failed':
        seq += 1;
        return [
          _result(
            id,
            '6',
            'applied',
            change: null,
            value: _pumpValue(
              '11',
              'failed',
              '1024',
              error: args['error'] as String,
            ),
          ),
          _eventLine('6', '$seq', _downloadChange('11', 'failed', '42')),
        ];
      default:
        // Stale or foreign pump events are silent noops: no value.
        return [_result(id, '6', 'applied', change: null)];
    }
  });
  final client = await _connected(transport);
  final tap = _EventTap(client);
  final attempt = DownloadAttemptRef('11', '1');

  final progress = await client.pumpDownloadEvent(
    '11',
    '101',
    attempt,
    'progress',
    bytes: '512',
  );
  final progressCommand = transport.sent.last;
  _checkEnvelope(progressCommand, 'download.event');
  _check(
    _sameJson(_argsOf(progressCommand), <String, Object?>{
      'job': '11',
      'source_id': '101',
      'attempt': <String, Object?>{'job': '11', 'serial': '1'},
      'event': 'progress',
      'bytes': '512',
    }),
    'progress pump args',
  );
  _check(progress.changed, 'progress applied');
  _check(progress.job == '11', 'progress job');
  _check(
    progress.phase == 'active' && progress.bytes == '512',
    'progress state',
  );
  _check(progress.error == null, 'progress error absent');
  await _flushEvents();
  _check(tap.events.isEmpty, 'progress emits no event');

  final verifiedEvent = tap.next();
  final verified = await client.pumpDownloadEvent(
    '11',
    '101',
    attempt,
    'verified',
  );
  final verifiedCommand = transport.sent.last;
  _check(
    _sameJson(_argsOf(verifiedCommand), <String, Object?>{
      'job': '11',
      'source_id': '101',
      'attempt': <String, Object?>{'job': '11', 'serial': '1'},
      'event': 'verified',
    }),
    'verified pump args omit bytes and error',
  );
  _check(verified.changed && verified.phase == 'published', 'verified state');
  _check(verified.bytes == '1024', 'verified bytes');
  final publishedEv = await verifiedEvent;
  _check(
    _sameJson(publishedEv.change, _downloadChange('11', 'published', '42')),
    'published event delivered',
  );

  final failedEvent = tap.next();
  final failed = await client.pumpDownloadEvent(
    '11',
    '101',
    attempt,
    'failed',
    error: 'corrupted',
  );
  final failedCommand = transport.sent.last;
  _check(
    _sameJson(_argsOf(failedCommand), <String, Object?>{
      'job': '11',
      'source_id': '101',
      'attempt': <String, Object?>{'job': '11', 'serial': '1'},
      'event': 'failed',
      'error': 'corrupted',
    }),
    'failed pump args carry error without bytes',
  );
  _check(failed.changed && failed.phase == 'failed', 'failed state');
  _check(failed.error == 'corrupted', 'failed error name');
  final failedEv = await failedEvent;
  _check(
    _sameJson(failedEv.change, _downloadChange('11', 'failed', '42')),
    'failed event delivered',
  );

  // A stale attempt is a silent noop: applied, change null, no value.
  final noop = await client.pumpDownloadEvent(
    '11',
    '101',
    DownloadAttemptRef('11', '9'),
    'progress',
    bytes: '1',
  );
  _check(!noop.changed, 'stale pump event is a noop');
  _check(noop.job == null && noop.phase == null, 'noop carries no fields');
  _check(noop.bytes == null && noop.error == null, 'noop carries no bytes');
  _check(
    noop.toString().contains('DownloadEventResult'),
    'event result toString',
  );
  client.detach();
}

Future<void> _restoreDownload() async {
  var seq = 0;
  final transport = _scriptedHost((command) async {
    if (command['op'] != 'download.restore') {
      throw StateError('unexpected op ${command['op']}');
    }
    seq += 1;
    final id = command['id'] as String;
    return [
      _result(
        id,
        '6',
        'applied',
        change: null,
        value: _restoreValue('21', '201'),
      ),
      _eventLine('6', '$seq', _downloadChange('21', 'published', '42')),
    ];
  });
  final client = await _connected(transport);
  final tap = _EventTap(client);
  final eventFuture = tap.next();
  final result = await client.restoreDownload(
    '21',
    '201',
    ItemRef('track', '42'),
  );
  final command = transport.sent.last;
  _checkEnvelope(command, 'download.restore');
  _check(
    _sameJson(_argsOf(command), <String, Object?>{
      'job': '21',
      'source_id': '201',
      'item': <String, Object?>{'kind': 'track', 'id': '42'},
    }),
    'download.restore args',
  );
  _check(result.job == '21' && result.sourceId == '201', 'restore identities');
  _check(result.phase == DownloadPhase.published, 'restore phase published');
  _check(
    result.toString().contains('DownloadRestoreResult'),
    'restore toString',
  );
  final event = await eventFuture;
  _check(
    _sameJson(event.change, _downloadChange('21', 'published', '42')),
    'restore published event',
  );
  client.detach();
}

// ---------------------------------------------------------------------------
// Phases, errors, pagination and revision fencing
// ---------------------------------------------------------------------------

const List<String> _phases = <String>[
  'idle',
  'active',
  'paused',
  'verifying',
  'published',
  'cancelled',
  'failed',
  'revoked',
];

const List<String> _errors = <String>[
  'cancelled',
  'revoked',
  'identity_mismatch',
  'corrupted',
  'transfer',
  'unsupported',
];

Future<void> _phasesAndErrors() async {
  final transport = _scriptedHost((command) async {
    final id = command['id'] as String;
    final op = command['op'] as String;
    switch (op) {
      case 'download.list':
        return [
          _result(
            id,
            '6',
            'applied',
            change: null,
            value: _listValue('1', '14', false, [
              for (var i = 0; i < _phases.length; i++)
                _row('${i + 1}', '${100 + i}', '42', _phases[i], '0', serial: '1'),
              for (var i = 0; i < _errors.length; i++)
                _row(
                  '${9 + i}',
                  '${200 + i}',
                  '42',
                  'failed',
                  '0',
                  serial: '1',
                  error: _errors[i],
                ),
            ]),
          ),
        ];
      case 'download.pause':
        final job = _argsOf(command)['job'] as String;
        return [
          _result(
            id,
            '6',
            'applied',
            change: null,
            value: _pauseValue(job, _phases[int.parse(job) - 1], '1'),
          ),
        ];
      case 'download.event':
        final error = _argsOf(command)['error'] as String;
        return [
          _result(
            id,
            '6',
            'applied',
            change: null,
            value: _pumpValue('11', 'failed', '0', error: error),
          ),
        ];
      default:
        throw StateError('unexpected op $op');
    }
  });
  final client = await _connected(transport);

  final list = await client.listDownloads('0', '20');
  _check(list.rows.length == 14, 'all phase and error rows parse');
  for (var i = 0; i < _phases.length; i++) {
    _check(list.rows[i].phase == _phases[i], 'row phase ${_phases[i]}');
  }
  for (var i = 0; i < _errors.length; i++) {
    _check(list.rows[8 + i].error == _errors[i], 'row error ${_errors[i]}');
  }
  for (var i = 0; i < _phases.length; i++) {
    final job = '${i + 1}';
    final state = await client.pauseDownload(
      job,
      '101',
      DownloadAttemptRef(job, '1'),
    );
    _check(state.phase == _phases[i], 'pause value phase ${_phases[i]}');
  }
  for (final error in _errors) {
    final result = await client.pumpDownloadEvent(
      '11',
      '101',
      DownloadAttemptRef('11', '1'),
      'failed',
      error: error,
    );
    _check(result.changed, 'pump error $error applied');
    _check(result.error == error, 'pump error name $error');
    _check(result.phase == 'failed', 'pump error phase $error');
  }
  _check(DownloadPhase.values.length == 8, 'DownloadPhase.values size');
  _check(DownloadErrors.values.length == 6, 'DownloadErrors.values size');
  client.detach();
}

Future<void> _listPaginationAndRevision() async {
  final transport = _scriptedHost((command) async {
    final id = command['id'] as String;
    final args = _argsOf(command);
    if (args['start'] == '0') {
      return [
        _result(
          id,
          '6',
          'applied',
          change: null,
          value: _listValue('5', '3', true, [
            _row('11', '101', '42', 'active', '512', serial: '1'),
            _row('12', '102', '43', 'paused', '256', serial: '2'),
          ]),
        ),
      ];
    }
    // The continuation row omits the optional attempt and error keys.
    return [
      _result(
        id,
        '6',
        'applied',
        change: null,
        value: _listValue('5', '3', false, [
          _row('13', '103', '44', 'published', '1024'),
        ]),
      ),
    ];
  });
  final client = await _connected(transport);
  final page1 = await client.listDownloads('0', '2');
  _check(page1.revision == '5' && page1.total == '3', 'page 1 revision/total');
  _check(page1.hasMore && page1.rows.length == 2, 'page 1 continuation');
  _check(
    _sameJson(_argsOf(transport.sent.last), <String, Object?>{
      'start': '0',
      'limit': '2',
    }),
    'page 1 args',
  );
  final page2 = await client.listDownloads('2', '2', revision: page1.revision);
  _check(!page2.hasMore && page2.rows.length == 1, 'page 2 terminal');
  _check(page2.revision == '5', 'page 2 revision');
  _check(
    _sameJson(_argsOf(transport.sent.last), <String, Object?>{
      'start': '2',
      'limit': '2',
      'revision': '5',
    }),
    'page 2 args carry the revision',
  );
  final row = page2.rows.single;
  _check(row.attempt == null, 'row without attempt parses null');
  _check(row.error == null, 'row without error parses null');
  _check(row.phase == 'published' && row.bytes == '1024', 'page 2 row fields');
  client.detach();
}

// ---------------------------------------------------------------------------
// Refusals and error propagation
// ---------------------------------------------------------------------------

Future<void> _refusals() async {
  var refusal = 'stale_attempt';
  final transport = _scriptedHost((command) async {
    return [
      _result(command['id'] as String, '6', 'refused', refusal: refusal),
    ];
  });
  final client = await _connected(transport);
  final attempt = DownloadAttemptRef('11', '1');
  final item = ItemRef('track', '42');

  Future<void> expectRefusal(
    String code,
    Future<Object?> Function() call,
    String label,
  ) async {
    refusal = code;
    var caught = Object();
    try {
      await call();
    } catch (error) {
      caught = error;
    }
    _check(
      caught is BridgeRefusedException,
      'refusal surfaces as BridgeRefusedException: $label (got $caught)',
    );
    _check(
      (caught as BridgeRefusedException).refusal == code,
      'refusal code $code preserved: $label',
    );
  }

  await expectRefusal(
    'download_bound',
    () => client.startDownload('11', '101', item, '7', '8'),
    'start bound',
  );
  await expectRefusal(
    'download_conflict',
    () => client.startDownload('11', '101', item, '7', '8'),
    'start conflict',
  );
  await expectRefusal(
    'invalid_item',
    () => client.startDownload('11', '101', item, '7', '8'),
    'start item',
  );
  await expectRefusal(
    'stale_attempt',
    () => client.pauseDownload('11', '101', attempt),
    'pause stale attempt',
  );
  await expectRefusal(
    'missing_download',
    () => client.pauseDownload('11', '101', attempt),
    'pause missing',
  );
  await expectRefusal(
    'stale_attempt',
    () => client.resumeDownload('11', '101', attempt),
    'resume stale attempt',
  );
  await expectRefusal(
    'missing_download',
    () => client.resumeDownload('11', '101', attempt),
    'resume missing',
  );
  await expectRefusal(
    'stale_attempt',
    () => client.cancelDownload('11', '101', attempt),
    'cancel stale attempt',
  );
  await expectRefusal(
    'stale_attempt',
    () => client.removeDownload('11', '101', attempt),
    'remove stale attempt',
  );
  await expectRefusal(
    'missing_download',
    () => client.retryDownload('11', '101'),
    'retry missing',
  );
  await expectRefusal(
    'stale_attempt',
    () => client.retryDownload('11', '101'),
    'retry stale source',
  );
  await expectRefusal(
    'download_bound',
    () => client.retryDownload('11', '101'),
    'retry bound',
  );
  await expectRefusal(
    'download_conflict',
    () => client.restoreDownload('11', '101', item),
    'restore conflict',
  );
  await expectRefusal(
    'invalid_item',
    () => client.restoreDownload('11', '101', item),
    'restore item',
  );
  await expectRefusal(
    'invalid_event',
    () => client.pumpDownloadEvent('11', '101', attempt, 'explode'),
    'pump invalid event',
  );
  await expectRefusal(
    'invalid_event',
    () => client.pumpDownloadEvent('11', '101', attempt, 'failed'),
    'pump missing error',
  );
  await expectRefusal(
    'stale_revision',
    () => client.listDownloads('0', '10', revision: '1'),
    'list stale revision',
  );
  await expectRefusal(
    'stale_client',
    () => client.listDownloads('0', '10'),
    'list stale client',
  );
  client.detach();
}

Future<void> _errorPropagation() async {
  var mode = 'failed';
  final transport = _scriptedHost((command) async {
    final id = command['id'] as String;
    switch (mode) {
      case 'transport':
        throw StateError('boom');
      case 'failed':
        return [_result(id, '6', 'failed', error: 'not_ready')];
      case 'error':
        return [_errorLine('6', 'unknown_op', id: id)];
      default:
        return [
          _result(
            id,
            '6',
            'applied',
            change: null,
            value: _jobPhaseValue('11', 'cancelled'),
          ),
        ];
    }
  });
  final client = await _connected(transport);
  final attempt = DownloadAttemptRef('11', '1');

  var caught = Object();
  try {
    await client.cancelDownload('11', '101', attempt);
  } catch (error) {
    caught = error;
  }
  _check(caught is BridgeFailedException, 'failed status propagates');
  _check((caught as BridgeFailedException).code == 'not_ready', 'failed code');

  mode = 'error';
  caught = Object();
  try {
    await client.cancelDownload('11', '101', attempt);
  } catch (error) {
    caught = error;
  }
  _check(caught is BridgeErrorException, 'error envelope propagates');
  _check((caught as BridgeErrorException).code == 'unknown_op', 'error code');

  mode = 'transport';
  caught = Object();
  try {
    await client.cancelDownload('11', '101', attempt);
  } catch (error) {
    caught = error;
  }
  _check(caught is BridgeTransportException, 'transport error propagates');

  mode = 'good';
  final state = await client.cancelDownload('11', '101', attempt);
  _check(state.changed && state.phase == 'cancelled', 'call after errors works');
  client.detach();
}

// ---------------------------------------------------------------------------
// Malformed replies, one group per op shape
// ---------------------------------------------------------------------------

Future<void> _malformedStartReplies() async {
  late Future<List<String>> Function(Map<String, Object?> command) responder;
  final transport = _scriptedHost((command) => responder(command));
  final client = await _connected(transport);
  final item = ItemRef('track', '42');

  String idOf(Map<String, Object?> command) => command['id'] as String;

  Future<void> expectProtocol(
    Future<List<String>> Function(Map<String, Object?> command) script,
    String label,
  ) async {
    responder = script;
    var caught = Object();
    try {
      await client.startDownload('11', '101', item, '7', '8');
    } catch (error) {
      caught = error;
    }
    _check(
      caught is BridgeProtocolException,
      'malformed start reply refused: $label (got $caught)',
    );
  }

  Future<List<String>> Function(Map<String, Object?>) appliedWith(Object? value) =>
      (command) async => [
        _result(idOf(command), '6', 'applied', change: null, value: value),
      ];

  await expectProtocol(
    (command) async => [_result(idOf(command), '6', 'applied', change: null)],
    'reply without a value',
  );
  await expectProtocol(
    appliedWith(<String, Object?>{
      ..._startValue('11', '101', '1', 'active'),
      'extra': 1,
    }),
    'value extra key',
  );
  await expectProtocol(
    appliedWith(<String, Object?>{
      'job': '11',
      'source_id': '101',
      'attempt': _attempt('11', '1'),
    }),
    'value missing phase',
  );
  await expectProtocol(
    appliedWith(_startValue('11', '101', '1', 'bogus')),
    'value unknown phase',
  );
  await expectProtocol(
    appliedWith(<String, Object?>{
      ..._startValue('11', '101', '1', 'active'),
      'job': 11,
    }),
    'value integer job',
  );
  await expectProtocol(
    appliedWith(_startValue('011', '101', '1', 'active')),
    'value leading-zero job',
  );
  await expectProtocol(
    appliedWith(_startValue('18446744073709551616', '101', '1', 'active')),
    'value overflowing job',
  );
  await expectProtocol(
    appliedWith(<String, Object?>{
      'job': '11',
      'source_id': '101',
      'attempt': <String, Object?>{'job': '11'},
      'phase': 'active',
    }),
    'attempt missing serial',
  );
  await expectProtocol(
    appliedWith(<String, Object?>{
      'job': '11',
      'source_id': '101',
      'attempt': <String, Object?>{
        'job': '11',
        'serial': '1',
        'extra': 1,
      },
      'phase': 'active',
    }),
    'attempt extra key',
  );
  await expectProtocol(
    appliedWith(<String, Object?>{
      ..._startValue('11', '101', '1', 'active'),
      'bytes': '5',
    }),
    'value with an unknown bytes key',
  );
  // Well-formed shapes of the wrong op are refused by the per-op check.
  await expectProtocol(
    appliedWith(_jobPhaseValue('11', 'active')),
    'reply carrying a cancel-shaped value',
  );
  await expectProtocol(
    appliedWith(_pauseValue('11', 'active', '1')),
    'reply carrying a pause-shaped value',
  );
  // Identity mismatches.
  await expectProtocol(
    appliedWith(_startValue('12', '101', '1', 'active')),
    'reply job mismatch',
  );
  await expectProtocol(
    appliedWith(_startValue('11', '102', '1', 'active')),
    'reply source_id mismatch',
  );
  await expectProtocol(
    appliedWith(<String, Object?>{
      'job': '11',
      'source_id': '101',
      'attempt': _attempt('12', '1'),
      'phase': 'active',
    }),
    'reply attempt job mismatch',
  );
  // Unexpected change content: every download result carries change null.
  await expectProtocol(
    (command) async => [
      _result(
        idOf(command),
        '6',
        'applied',
        change: <String, Object?>{
          'kind': 'favorite',
          'item': <String, Object?>{'kind': 'track', 'id': '42'},
        },
        value: _startValue('11', '101', '1', 'active'),
      ),
    ],
    'reply with a non-null change',
  );
  client.detach();
}

Future<void> _malformedListReplies() async {
  late Future<List<String>> Function(Map<String, Object?> command) responder;
  final transport = _scriptedHost((command) => responder(command));
  final client = await _connected(transport);

  String idOf(Map<String, Object?> command) => command['id'] as String;

  Future<void> expectProtocol(
    Future<List<String>> Function(Map<String, Object?> command) script,
    String label, {
    String? revision,
  }) async {
    responder = script;
    var caught = Object();
    try {
      await client.listDownloads('0', '10', revision: revision);
    } catch (error) {
      caught = error;
    }
    _check(
      caught is BridgeProtocolException,
      'malformed list reply refused: $label (got $caught)',
    );
  }

  Future<List<String>> Function(Map<String, Object?>) appliedWith(Object? value) =>
      (command) async => [
        _result(idOf(command), '6', 'applied', change: null, value: value),
      ];

  await expectProtocol(
    (command) async => [_result(idOf(command), '6', 'applied', change: null)],
    'reply without a value',
  );
  await expectProtocol(
    appliedWith(<String, Object?>{
      ..._listValue('1', '0', false, <Object?>[]),
      'extra': 1,
    }),
    'value extra key',
  );
  await expectProtocol(
    appliedWith(<String, Object?>{
      'revision': '1',
      'total': '0',
      'has_more': 'false',
      'rows': <Object?>[],
    }),
    'has_more not a boolean',
  );
  await expectProtocol(
    appliedWith(<String, Object?>{
      'revision': '1',
      'total': '0',
      'has_more': false,
      'rows': 'none',
    }),
    'rows not an array',
  );
  await expectProtocol(
    appliedWith(_listValue('1', '1', false, [
      <String, Object?>{
        'job': '11',
        'source_id': '101',
        'item': <String, Object?>{'kind': 'track', 'id': '42'},
        'phase': 'active',
      },
    ])),
    'row missing bytes',
  );
  await expectProtocol(
    appliedWith(_listValue('1', '1', false, [
      <String, Object?>{
        ..._row('11', '101', '42', 'active', '0'),
        'extra': 1,
      },
    ])),
    'row extra key',
  );
  await expectProtocol(
    appliedWith(_listValue('1', '1', false, [
      <String, Object?>{
        'job': '11',
        'source_id': '101',
        'item': <String, Object?>{'kind': 'album', 'id': '42'},
        'phase': 'active',
        'bytes': '0',
      },
    ])),
    'row non-track item',
  );
  await expectProtocol(
    appliedWith(_listValue('1', '1', false, [
      _row('11', '101', '42', 'bogus', '0'),
    ])),
    'row unknown phase',
  );
  await expectProtocol(
    appliedWith(_listValue('1', '1', false, [
      _row('11', '101', '42', 'failed', '0', error: 'bogus'),
    ])),
    'row unknown error',
  );
  await expectProtocol(
    appliedWith(_listValue('1', '1', false, [
      <String, Object?>{
        ..._row('11', '101', '42', 'failed', '0'),
        'error': 5,
      },
    ])),
    'row integer error',
  );
  await expectProtocol(
    appliedWith(_listValue('1', '1', false, [
      <String, Object?>{
        ..._row('11', '101', '42', 'active', '0'),
        'attempt': <String, Object?>{'job': '11'},
      },
    ])),
    'row malformed attempt',
  );
  await expectProtocol(
    appliedWith(<String, Object?>{
      'revision': 1,
      'total': '0',
      'has_more': false,
      'rows': <Object?>[],
    }),
    'integer revision',
  );
  await expectProtocol(
    appliedWith(_jobPhaseValue('11', 'active')),
    'reply carrying a cancel-shaped value',
  );
  await expectProtocol(
    appliedWith(_listValue('2', '0', false, <Object?>[])),
    'revision mismatch',
    revision: '1',
  );
  await expectProtocol(
    (command) async => [
      _result(
        idOf(command),
        '6',
        'applied',
        change: null,
        value: _listValue('1', '0', false, <Object?>[]),
      ),
      _eventLine('6', '1', _downloadChange('11', 'started', '42')),
    ],
    'reply with an event',
  );
  await expectProtocol(
    (command) async => [
      _result(
        idOf(command),
        '6',
        'applied',
        change: <String, Object?>{
          'kind': 'favorite',
          'item': <String, Object?>{'kind': 'track', 'id': '42'},
        },
        value: _listValue('1', '0', false, <Object?>[]),
      ),
    ],
    'reply with a non-null change',
  );
  client.detach();
}

Future<void> _malformedPauseReplies() async {
  late Future<List<String>> Function(Map<String, Object?> command) responder;
  final transport = _scriptedHost((command) => responder(command));
  final client = await _connected(transport);
  final attempt = DownloadAttemptRef('11', '1');

  String idOf(Map<String, Object?> command) => command['id'] as String;

  Future<void> expectProtocol(
    Future<List<String>> Function(Map<String, Object?> command) script,
    String label,
  ) async {
    responder = script;
    var caught = Object();
    try {
      await client.pauseDownload('11', '101', attempt);
    } catch (error) {
      caught = error;
    }
    _check(
      caught is BridgeProtocolException,
      'malformed pause reply refused: $label (got $caught)',
    );
  }

  Future<List<String>> Function(Map<String, Object?>) appliedWith(Object? value) =>
      (command) async => [
        _result(idOf(command), '6', 'applied', change: null, value: value),
      ];

  await expectProtocol(
    (command) async => [_result(idOf(command), '6', 'applied', change: null)],
    'reply without a value',
  );
  await expectProtocol(
    appliedWith(_jobPhaseValue('11', 'paused')),
    'reply missing the attempt (cancel-shaped value)',
  );
  await expectProtocol(
    appliedWith(<String, Object?>{
      'job': '11',
      'source_id': '101',
      'phase': 'paused',
      'attempt': _attempt('11', '1'),
    }),
    'reply carrying a start-shaped value',
  );
  await expectProtocol(
    appliedWith(_pauseValue('12', 'paused', '1')),
    'reply job mismatch',
  );
  await expectProtocol(
    appliedWith(<String, Object?>{
      'job': '11',
      'phase': 'paused',
      'attempt': _attempt('12', '1'),
    }),
    'reply attempt job mismatch',
  );
  await expectProtocol(
    appliedWith(_pauseValue('11', 'bogus', '1')),
    'reply unknown phase',
  );
  await expectProtocol(
    appliedWith(<String, Object?>{
      'job': '11',
      'phase': 'paused',
      'attempt': <String, Object?>{'job': '11', 'serial': 'x'},
    }),
    'reply non-canonical attempt serial',
  );
  await expectProtocol(
    (command) async => [
      _result(
        idOf(command),
        '6',
        'applied',
        change: null,
        value: _pauseValue('11', 'paused', '1'),
      ),
      _eventLine('6', '1', _downloadChange('11', 'started', '42')),
    ],
    'reply with an event',
  );
  await expectProtocol(
    (command) async => [
      _result(
        idOf(command),
        '6',
        'applied',
        change: <String, Object?>{
          'kind': 'favorite',
          'item': <String, Object?>{'kind': 'track', 'id': '42'},
        },
        value: _pauseValue('11', 'paused', '1'),
      ),
    ],
    'reply with a non-null change',
  );
  client.detach();
}

Future<void> _malformedCancelRemoveReplies() async {
  late Future<List<String>> Function(Map<String, Object?> command) responder;
  var op = 'download.cancel';
  final transport = _scriptedHost((command) => responder(command));
  final client = await _connected(transport);
  final attempt = DownloadAttemptRef('11', '1');

  String idOf(Map<String, Object?> command) => command['id'] as String;

  Future<void> expectProtocol(
    Future<List<String>> Function(Map<String, Object?> command) script,
    String label,
  ) async {
    responder = script;
    var caught = Object();
    try {
      if (op == 'download.cancel') {
        await client.cancelDownload('11', '101', attempt);
      } else {
        await client.removeDownload('11', '101', attempt);
      }
    } catch (error) {
      caught = error;
    }
    _check(
      caught is BridgeProtocolException,
      'malformed $op reply refused: $label (got $caught)',
    );
  }

  Future<List<String>> Function(Map<String, Object?>) appliedWith(Object? value) =>
      (command) async => [
        _result(idOf(command), '6', 'applied', change: null, value: value),
      ];

  for (final target in ['download.cancel', 'download.remove']) {
    op = target;
    await expectProtocol(
      appliedWith(_pauseValue('11', 'cancelled', '1')),
      'reply carrying a pause-shaped value',
    );
    await expectProtocol(
      appliedWith(_pumpValue('11', 'cancelled', '5')),
      'reply carrying a pump-shaped value',
    );
    await expectProtocol(
      appliedWith(<String, Object?>{'job': '11'}),
      'reply missing phase',
    );
    await expectProtocol(
      appliedWith(<String, Object?>{
        'job': '11',
        'phase': 'cancelled',
        'zzz': 1,
      }),
      'reply extra key',
    );
    await expectProtocol(
      appliedWith(_jobPhaseValue('12', 'cancelled')),
      'reply job mismatch',
    );
    await expectProtocol(
      appliedWith(_jobPhaseValue('11', 'bogus')),
      'reply unknown phase',
    );
  }

  // Event transition fencing per op.
  op = 'download.cancel';
  await expectProtocol(
    (command) async => [
      _result(
        idOf(command),
        '6',
        'applied',
        change: null,
        value: _jobPhaseValue('11', 'cancelled'),
      ),
      _eventLine('6', '1', _downloadChange('11', 'revoked', '42')),
    ],
    'reply with a revoked event',
  );
  op = 'download.remove';
  await expectProtocol(
    (command) async => [
      _result(
        idOf(command),
        '6',
        'applied',
        change: null,
        value: _jobPhaseValue('11', 'revoked'),
      ),
      _eventLine('6', '1', _downloadChange('11', 'cancelled', '42')),
    ],
    'reply with a cancelled event',
  );
  await expectProtocol(
    (command) async => [
      _result(
        idOf(command),
        '6',
        'applied',
        change: null,
        value: _jobPhaseValue('11', 'revoked'),
      ),
      _eventLine('6', '1', _downloadChange('12', 'revoked', '42')),
    ],
    'reply with an event for another job',
  );
  client.detach();
}

Future<void> _malformedPumpReplies() async {
  late Future<List<String>> Function(Map<String, Object?> command) responder;
  final transport = _scriptedHost((command) => responder(command));
  final client = await _connected(transport);
  final attempt = DownloadAttemptRef('11', '1');

  String idOf(Map<String, Object?> command) => command['id'] as String;

  Future<void> expectProtocol(
    Future<List<String>> Function(Map<String, Object?> command) script,
    String label,
  ) async {
    responder = script;
    var caught = Object();
    try {
      await client.pumpDownloadEvent('11', '101', attempt, 'progress', bytes: '5');
    } catch (error) {
      caught = error;
    }
    _check(
      caught is BridgeProtocolException,
      'malformed pump reply refused: $label (got $caught)',
    );
  }

  Future<List<String>> Function(Map<String, Object?>) appliedWith(Object? value) =>
      (command) async => [
        _result(idOf(command), '6', 'applied', change: null, value: value),
      ];

  await expectProtocol(
    appliedWith(_jobPhaseValue('11', 'active')),
    'reply missing bytes (cancel-shaped value)',
  );
  await expectProtocol(
    appliedWith(_pauseValue('11', 'active', '1')),
    'reply carrying a pause-shaped value',
  );
  await expectProtocol(
    appliedWith(_pumpValue('11', 'active', '5', error: 'bogus')),
    'reply unknown error',
  );
  await expectProtocol(
    appliedWith(<String, Object?>{
      'job': '11',
      'phase': 'active',
      'bytes': '5',
      'error': 5,
    }),
    'reply integer error',
  );
  await expectProtocol(
    appliedWith(<String, Object?>{
      'job': '11',
      'phase': 'active',
      'bytes': '05',
    }),
    'reply non-canonical bytes',
  );
  await expectProtocol(
    appliedWith(<String, Object?>{
      'job': '11',
      'phase': 'active',
      'bytes': 5,
    }),
    'reply integer bytes',
  );
  await expectProtocol(
    appliedWith(<String, Object?>{
      ..._pumpValue('11', 'active', '5'),
      'extra': 1,
    }),
    'reply extra key',
  );
  await expectProtocol(
    appliedWith(_pumpValue('12', 'active', '5')),
    'reply job mismatch',
  );
  await expectProtocol(
    appliedWith(_pumpValue('11', 'bogus', '5')),
    'reply unknown phase',
  );
  await expectProtocol(
    (command) async => [
      _result(
        idOf(command),
        '6',
        'applied',
        change: null,
        value: _pumpValue('11', 'published', '5'),
      ),
      _eventLine('6', '1', _downloadChange('11', 'started', '42')),
    ],
    'reply with a started event',
  );
  await expectProtocol(
    (command) async => [
      _result(
        idOf(command),
        '6',
        'applied',
        change: <String, Object?>{
          'kind': 'favorite',
          'item': <String, Object?>{'kind': 'track', 'id': '42'},
        },
        value: _pumpValue('11', 'active', '5'),
      ),
    ],
    'reply with a non-null change',
  );
  client.detach();
}

Future<void> _malformedRestoreReplies() async {
  late Future<List<String>> Function(Map<String, Object?> command) responder;
  final transport = _scriptedHost((command) => responder(command));
  final client = await _connected(transport);
  final item = ItemRef('track', '42');

  String idOf(Map<String, Object?> command) => command['id'] as String;

  Future<void> expectProtocol(
    Future<List<String>> Function(Map<String, Object?> command) script,
    String label,
  ) async {
    responder = script;
    var caught = Object();
    try {
      await client.restoreDownload('21', '201', item);
    } catch (error) {
      caught = error;
    }
    _check(
      caught is BridgeProtocolException,
      'malformed restore reply refused: $label (got $caught)',
    );
  }

  Future<List<String>> Function(Map<String, Object?>) appliedWith(Object? value) =>
      (command) async => [
        _result(idOf(command), '6', 'applied', change: null, value: value),
      ];

  await expectProtocol(
    (command) async => [_result(idOf(command), '6', 'applied', change: null)],
    'reply without a value',
  );
  await expectProtocol(
    appliedWith(<String, Object?>{
      'job': '21',
      'source_id': '201',
      'phase': 'active',
    }),
    'reply phase not published',
  );
  await expectProtocol(
    appliedWith(<String, Object?>{
      ..._restoreValue('21', '201'),
      'extra': 1,
    }),
    'reply extra key',
  );
  await expectProtocol(
    appliedWith(_jobPhaseValue('21', 'published')),
    'reply missing source_id (cancel-shaped value)',
  );
  await expectProtocol(
    appliedWith(_startValue('21', '201', '1', 'published')),
    'reply carrying a start-shaped value',
  );
  await expectProtocol(
    appliedWith(_restoreValue('22', '201')),
    'reply job mismatch',
  );
  await expectProtocol(
    appliedWith(_restoreValue('21', '202')),
    'reply source_id mismatch',
  );
  await expectProtocol(
    (command) async => [
      _result(
        idOf(command),
        '6',
        'applied',
        change: null,
        value: _restoreValue('21', '201'),
      ),
      _eventLine('6', '1', _downloadChange('21', 'published', '43')),
    ],
    'reply with an event for another item',
  );
  await expectProtocol(
    (command) async => [
      _result(
        idOf(command),
        '6',
        'applied',
        change: null,
        value: _restoreValue('21', '201'),
      ),
      _eventLine('6', '1', _downloadChange('21', 'started', '42')),
    ],
    'reply with a started event',
  );
  client.detach();
}

Future<void> _malformedEvents() async {
  late Future<List<String>> Function(Map<String, Object?> command) responder;
  final transport = _scriptedHost((command) => responder(command));
  final client = await _connected(transport);
  final item = ItemRef('track', '42');

  Future<void> expectProtocol(
    Future<List<String>> Function(Map<String, Object?> command) script,
    String label,
  ) async {
    responder = script;
    var caught = Object();
    try {
      await client.startDownload('11', '101', item, '7', '8');
    } catch (error) {
      caught = error;
    }
    _check(
      caught is BridgeProtocolException,
      'malformed event refused: $label (got $caught)',
    );
  }

  Future<List<String>> Function(Map<String, Object?>) withEvent(Object? change) =>
      (command) async => [
        _result(
          command['id'] as String,
          '6',
          'applied',
          change: null,
          value: _startValue('11', '101', '1', 'active'),
        ),
        _eventLine('6', '1', change),
      ];

  // Wire-level rejections of malformed download changes.
  await expectProtocol(
    withEvent(<String, Object?>{
      'kind': 'download',
      'job': '11',
      'phase': 'active',
      'item': <String, Object?>{'kind': 'track', 'id': '42'},
    }),
    'download event with a value phase instead of a transition',
  );
  await expectProtocol(
    withEvent(_downloadChange('11', 'bogus', '42')),
    'download event with an unknown transition',
  );
  await expectProtocol(
    withEvent(<String, Object?>{
      'kind': 'download',
      'job': '11',
      'phase': 'started',
      'item': <String, Object?>{'kind': 'album', 'id': '42'},
    }),
    'download event with a non-track item',
  );
  await expectProtocol(
    withEvent(<String, Object?>{
      'kind': 'download',
      'phase': 'started',
      'item': <String, Object?>{'kind': 'track', 'id': '42'},
    }),
    'download event missing job',
  );
  await expectProtocol(
    withEvent(<String, Object?>{
      ..._downloadChange('11', 'started', '42'),
      'extra': 1,
    }),
    'download event extra key',
  );
  await expectProtocol(
    withEvent(<String, Object?>{
      'kind': 'download',
      'job': 11,
      'phase': 'started',
      'item': <String, Object?>{'kind': 'track', 'id': '42'},
    }),
    'download event integer job',
  );
  await expectProtocol(
    withEvent(<String, Object?>{
      'kind': 'download',
      'job': '11',
      'phase': 'started',
      'item': <String, Object?>{'kind': 'track'},
    }),
    'download event item missing id',
  );
  // Client-level rejections of well-formed but unexpected events.
  await expectProtocol(
    withEvent(_downloadChange('12', 'started', '42')),
    'download event for another job',
  );
  await expectProtocol(
    withEvent(_downloadChange('11', 'published', '42')),
    'start reply with a published event',
  );
  await expectProtocol(
    withEvent(_downloadChange('11', 'started', '43')),
    'start reply with an event for another item',
  );
  await expectProtocol(
    withEvent(<String, Object?>{
      'kind': 'favorite',
      'item': <String, Object?>{'kind': 'track', 'id': '42'},
    }),
    'start reply with a non-download event',
  );
  client.detach();
}

// ---------------------------------------------------------------------------
// Event delivery, attach gating and argument validation
// ---------------------------------------------------------------------------

Future<void> _eventDelivery() async {
  var seq = 0;
  final transport = _scriptedHost((command) async {
    final id = command['id'] as String;
    final op = command['op'] as String;
    switch (op) {
      case 'download.start':
        seq += 1;
        return [
          _result(
            id,
            '6',
            'applied',
            change: null,
            value: _startValue('11', '101', '1', 'active'),
          ),
          _eventLine('6', '$seq', _downloadChange('11', 'started', '42')),
        ];
      case 'download.event':
        seq += 1;
        return [
          _result(
            id,
            '6',
            'applied',
            change: null,
            value: _pumpValue('11', 'published', '1024'),
          ),
          _eventLine('6', '$seq', _downloadChange('11', 'published', '42')),
        ];
      case 'download.remove':
        seq += 1;
        return [
          _result(
            id,
            '6',
            'applied',
            change: null,
            value: _jobPhaseValue('11', 'revoked'),
          ),
          _eventLine('6', '$seq', _downloadChange('11', 'revoked', '42')),
        ];
      default:
        throw StateError('unexpected op $op');
    }
  });
  final callbackEvents = <BridgeEvent>[];
  final client = BridgeClient(transport.exchange, onEvent: callbackEvents.add);
  await client.connect('6');
  await client.attach();
  final tap = _EventTap(client);
  final first = tap.next();
  final second = tap.next();
  final third = tap.next();

  await client.startDownload('11', '101', ItemRef('track', '42'), '7', '8');
  await client.pumpDownloadEvent(
    '11',
    '101',
    DownloadAttemptRef('11', '1'),
    'verified',
  );
  await client.removeDownload('11', '101', DownloadAttemptRef('11', '1'));

  final event1 = await first;
  final event2 = await second;
  final event3 = await third;
  _check(
    event1.seq == '1' && event2.seq == '2' && event3.seq == '3',
    'event seqs increase',
  );
  _check(
    (event1.change['phase'] == 'started') &&
        (event2.change['phase'] == 'published') &&
        (event3.change['phase'] == 'revoked'),
    'event transition order',
  );
  _check(tap.events.length == 3, 'events stream delivered three events');
  _check(callbackEvents.length == 3, 'onEvent callback delivered three events');
  _check(
    _sameJson(callbackEvents[0].change, event1.change),
    'callback and stream see the same change',
  );
  for (final event in tap.events) {
    _check(event.change['kind'] == 'download', 'delivered change kind download');
    _check(event.change['job'] == '11', 'delivered change job');
    final item = (event.change['item'] as Map).cast<String, Object?>();
    _check(item['kind'] == 'track' && item['id'] == '42', 'delivered change item');
  }
  client.detach();
}

Future<void> _attachGating() async {
  final transport = _scriptedHost(
    (command) async => throw StateError('no operation expected'),
  );
  final client = BridgeClient(transport.exchange);
  final attempt = DownloadAttemptRef('11', '1');
  final item = ItemRef('track', '42');
  final ops = <String, Future<Object?> Function()>{
    'startDownload': () => client.startDownload('11', '101', item, '7', '8'),
    'listDownloads': () => client.listDownloads('0', '10'),
    'pauseDownload': () => client.pauseDownload('11', '101', attempt),
    'resumeDownload': () => client.resumeDownload('11', '101', attempt),
    'cancelDownload': () => client.cancelDownload('11', '101', attempt),
    'retryDownload': () => client.retryDownload('11', '101'),
    'removeDownload': () => client.removeDownload('11', '101', attempt),
    'pumpDownloadEvent': () => client.pumpDownloadEvent(
      '11',
      '101',
      attempt,
      'progress',
      bytes: '1',
    ),
    'restoreDownload': () => client.restoreDownload('11', '101', item),
  };
  for (final entry in ops.entries) {
    var threw = false;
    try {
      await entry.value();
    } on StateError {
      threw = true;
    }
    _check(threw, '${entry.key} refused while detached');
  }
  _check(transport.sent.isEmpty, 'no command sent while detached');

  await client.connect('6');
  for (final entry in ops.entries) {
    var threw = false;
    try {
      await entry.value();
    } on StateError {
      threw = true;
    }
    _check(threw, '${entry.key} refused while unattached');
  }
  _check(transport.sent.length == 1, 'only hello sent before attach');
  _check(transport.sent[0]['op'] == 'hello', 'the sent command is hello');
  client.detach();
}

Future<void> _argumentValidation() async {
  final transport = _scriptedHost(
    (command) async => throw StateError('no operation expected'),
  );
  final client = await _connected(transport);
  final sentBefore = transport.sent.length;
  final attempt = DownloadAttemptRef('11', '1');
  final item = ItemRef('track', '42');

  Future<void> expectArgument(
    Future<Object?> Function() call,
    String label,
  ) async {
    var threw = false;
    try {
      await call();
    } on ArgumentError {
      threw = true;
    }
    _check(threw, 'argument refused: $label');
    _check(transport.sent.length == sentBefore, 'no command sent: $label');
  }

  await expectArgument(
    () => client.startDownload('011', '101', item, '7', '8'),
    'start job leading zero',
  );
  await expectArgument(
    () => client.startDownload('11', '10a', item, '7', '8'),
    'start source_id non-digit',
  );
  await expectArgument(
    () => client.startDownload('11', '101', item, '', '8'),
    'start plugin_id empty',
  );
  await expectArgument(
    () => client.startDownload('11', '101', item, '7', '18446744073709551616'),
    'start provider_id overflow',
  );
  await expectArgument(
    () => client.startDownload('-1', '101', item, '7', '8'),
    'start job negative',
  );
  await expectArgument(
    () => client.startDownload('11', '101', ItemRef('artist', '42'), '7', '8'),
    'start item kind outside the item kinds',
  );
  await expectArgument(
    () => client.listDownloads('00', '10'),
    'list start leading zero',
  );
  await expectArgument(() => client.listDownloads('0', ''), 'list limit empty');
  await expectArgument(
    () => client.listDownloads('0', '10', revision: 'x'),
    'list revision non-digit',
  );
  await expectArgument(
    () => client.pauseDownload('11', '101', DownloadAttemptRef('11', '01')),
    'pause attempt serial leading zero',
  );
  await expectArgument(
    () => client.pauseDownload('', '101', attempt),
    'pause job empty',
  );
  await expectArgument(
    () => client.resumeDownload('11', '', attempt),
    'resume source_id empty',
  );
  await expectArgument(
    () => client.cancelDownload('11', '101', DownloadAttemptRef('', '1')),
    'cancel attempt job empty',
  );
  await expectArgument(
    () => client.removeDownload('11', '101', DownloadAttemptRef('11', '')),
    'remove attempt serial empty',
  );
  await expectArgument(
    () => client.retryDownload('11', '1.5'),
    'retry source_id non-digit',
  );
  await expectArgument(
    () => client.pumpDownloadEvent('11', '101', attempt, 'progress', bytes: '05'),
    'pump bytes leading zero',
  );
  await expectArgument(
    () => client.pumpDownloadEvent(
      '11',
      '101',
      attempt,
      'progress',
      bytes: '18446744073709551616',
    ),
    'pump bytes overflow',
  );
  await expectArgument(
    () => client.restoreDownload('21', '', item),
    'restore source_id empty',
  );
  await expectArgument(
    () => client.restoreDownload('21', '201', ItemRef('track', '042')),
    'restore item id leading zero',
  );
  client.detach();
}

// ---------------------------------------------------------------------------
// Direct wire decoder shape validation
// ---------------------------------------------------------------------------

void _wireShapeValidation() {
  String replyWith(Object? value) => jsonEncode(<String, Object?>{
    'v': 1,
    'kind': 'result',
    'id': '7',
    'session': '6',
    'status': 'applied',
    'change': null,
    'value': value,
  });

  String eventWith(Object? change) => jsonEncode(<String, Object?>{
    'v': 1,
    'kind': 'event',
    'session': '6',
    'seq': '1',
    'change': change,
  });

  var accepted = 0;
  void expectOk(String line, String label) {
    try {
      decodeReply(line);
      accepted += 1;
    } on FormatException catch (error) {
      throw StateError('wire refused $label: ${error.message}');
    }
  }

  void expectFormat(String line, String label) {
    var threw = false;
    try {
      decodeReply(line);
    } on FormatException {
      threw = true;
    }
    _check(threw, 'wire refuses $label');
  }

  // The bare noop reply (applied, change null, no value) decodes.
  final noop = decodeReply(jsonEncode(<String, Object?>{
    'v': 1,
    'kind': 'result',
    'id': '7',
    'session': '6',
    'status': 'applied',
    'change': null,
  }));
  _check(!noop.containsKey('value'), 'wire accepts the noop reply');

  // Every download value shape decodes.
  for (final phase in _phases) {
    expectOk(replyWith(_startValue('11', '101', '1', phase)), 'start value $phase');
  }
  expectOk(
    replyWith(_listValue('1', '3', true, [
      _row('11', '101', '42', 'active', '512', serial: '1'),
      _row('12', '102', '43', 'failed', '0', serial: '2', error: 'transfer'),
      _row('13', '103', '44', 'published', '1024'),
    ])),
    'list value with full and optional-key rows',
  );
  expectOk(replyWith(_listValue('1', '0', false, <Object?>[])), 'empty list value');
  expectOk(replyWith(_pauseValue('11', 'paused', '1')), 'pause value');
  expectOk(replyWith(_jobPhaseValue('11', 'cancelled')), 'cancel value');
  expectOk(replyWith(_pumpValue('11', 'active', '512')), 'pump value');
  expectOk(
    replyWith(_pumpValue('11', 'failed', '512', error: 'corrupted')),
    'pump value with error',
  );
  expectOk(replyWith(_restoreValue('21', '201')), 'restore value');
  for (final transition in [
    'started',
    'published',
    'failed',
    'cancelled',
    'revoked',
  ]) {
    expectOk(
      eventWith(_downloadChange('11', transition, '42')),
      'download event $transition',
    );
  }
  _check(accepted == 8 + 2 + 1 + 1 + 2 + 1 + 5, 'wire accepted every valid shape');

  // Pre-existing shapes still route to their own validators.
  expectOk(
    replyWith(<String, Object?>{
      'revision': '1',
      'total': '1',
      'has_more': false,
      'rows': [
        <String, Object?>{
          'item': <String, Object?>{'kind': 'track', 'id': '42'},
          'favorite': true,
        },
      ],
    }),
    'saved page regression',
  );
  expectOk(
    replyWith(<String, Object?>{
      'revision': '1',
      'total': '1',
      'has_more': false,
      'rows': [
        <String, Object?>{
          'id': '1',
          'name': 'mix',
          'revision': '1',
          'count': '3',
        },
      ],
    }),
    'playlist directory page regression',
  );
  expectOk(
    replyWith(<String, Object?>{
      'revision': '1',
      'total': '1',
      'has_more': false,
      'rows': [
        <String, Object?>{
          'id': '1',
          'name': 'mark',
          'edition': '9',
          'kind': 'page',
          'page': '3',
        },
      ],
    }),
    'bookmark page regression',
  );
  expectOk(
    replyWith(<String, Object?>{
      'revision': '1',
      'total': '0',
      'has_more': false,
      'rows': <Object?>[],
      'selected': null,
      'active': null,
    }),
    'queue page regression',
  );
  expectOk(
    replyWith(<String, Object?>{
      'lyrics_status': 'plain',
      'received_bytes': '5',
    }),
    'lyrics value regression',
  );

  // Malformed download values are refused.
  expectFormat(
    replyWith(<String, Object?>{
      ..._startValue('11', '101', '1', 'active'),
      'extra': 1,
    }),
    'start value extra key',
  );
  expectFormat(
    replyWith(<String, Object?>{
      'job': '11',
      'source_id': '101',
      'attempt': _attempt('11', '1'),
    }),
    'start value missing phase',
  );
  expectFormat(
    replyWith(_startValue('11', '101', '1', 'bogus')),
    'start value unknown phase',
  );
  expectFormat(
    replyWith(_startValue('011', '101', '1', 'active')),
    'start value leading-zero job',
  );
  expectFormat(
    replyWith(<String, Object?>{
      ..._startValue('11', '101', '1', 'active'),
      'job': 11,
    }),
    'start value integer job',
  );
  expectFormat(
    replyWith(_startValue('18446744073709551616', '101', '1', 'active')),
    'start value overflowing job',
  );
  expectFormat(
    replyWith(<String, Object?>{
      'job': '11',
      'source_id': '101',
      'attempt': <String, Object?>{'job': '11'},
      'phase': 'active',
    }),
    'start attempt missing serial',
  );
  expectFormat(
    replyWith(<String, Object?>{
      ..._startValue('11', '101', '1', 'active'),
      'bytes': '5',
    }),
    'start value with an unknown bytes key',
  );
  expectFormat(
    replyWith(<String, Object?>{'job': '11', 'source_id': '101'}),
    'restore-shaped value missing phase',
  );
  expectFormat(
    replyWith(<String, Object?>{
      'job': '21',
      'source_id': '201',
      'phase': 'active',
    }),
    'restore value phase not published',
  );
  expectFormat(
    replyWith(<String, Object?>{
      'job': '11',
      'phase': 'paused',
      'attempt': <String, Object?>{'job': '11', 'serial': 'x'},
    }),
    'pause value non-canonical serial',
  );
  expectFormat(
    replyWith(<String, Object?>{'job': '11'}),
    'cancel value missing phase',
  );
  expectFormat(
    replyWith(<String, Object?>{
      'job': '11',
      'phase': 'cancelled',
      'zzz': 1,
    }),
    'cancel value extra key',
  );
  expectFormat(
    replyWith(_pumpValue('11', 'active', '5', error: 'bogus')),
    'pump value unknown error',
  );
  expectFormat(
    replyWith(<String, Object?>{
      'job': '11',
      'phase': 'active',
      'bytes': '05',
    }),
    'pump value non-canonical bytes',
  );
  expectFormat(
    replyWith(<String, Object?>{
      'job': '11',
      'phase': 'failed',
      'error': 'transfer',
    }),
    'pump value error without bytes',
  );
  expectFormat(
    replyWith(<String, Object?>{
      'revision': '1',
      'total': '0',
      'has_more': 'false',
      'rows': <Object?>[],
    }),
    'list has_more not a boolean',
  );
  expectFormat(
    replyWith(_listValue('1', '1', false, [
      <String, Object?>{
        'job': '11',
        'source_id': '101',
        'item': <String, Object?>{'kind': 'track', 'id': '42'},
        'phase': 'active',
      },
    ])),
    'list row missing bytes',
  );
  expectFormat(
    replyWith(_listValue('1', '1', false, [
      <String, Object?>{
        ..._row('11', '101', '42', 'active', '0'),
        'extra': 1,
      },
    ])),
    'list row extra key',
  );
  expectFormat(
    replyWith(_listValue('1', '1', false, [
      <String, Object?>{
        'job': '11',
        'source_id': '101',
        'item': <String, Object?>{'kind': 'album', 'id': '42'},
        'phase': 'active',
        'bytes': '0',
      },
    ])),
    'list row non-track item',
  );
  expectFormat(
    replyWith(_listValue('1', '1', false, [
      _row('11', '101', '42', 'failed', '0', error: 'bogus'),
    ])),
    'list row unknown error',
  );
  expectFormat(
    replyWith(_listValue('1', '1', false, [
      <String, Object?>{
        ..._row('11', '101', '42', 'active', '0'),
        'attempt': <String, Object?>{'job': '11'},
      },
    ])),
    'list row malformed attempt',
  );
  expectFormat(
    replyWith(<String, Object?>{
      ..._listValue('1', '0', false, <Object?>[]),
      'extra': 1,
    }),
    'list value extra key',
  );

  // Malformed download events are refused.
  expectFormat(
    eventWith(<String, Object?>{
      'kind': 'download',
      'job': '11',
      'phase': 'active',
      'item': <String, Object?>{'kind': 'track', 'id': '42'},
    }),
    'download event with a value phase',
  );
  expectFormat(
    eventWith(_downloadChange('11', 'bogus', '42')),
    'download event unknown transition',
  );
  expectFormat(
    eventWith(<String, Object?>{
      'kind': 'download',
      'job': '11',
      'phase': 'started',
      'item': <String, Object?>{'kind': 'album', 'id': '42'},
    }),
    'download event non-track item',
  );
  expectFormat(
    eventWith(<String, Object?>{
      'kind': 'download',
      'phase': 'started',
      'item': <String, Object?>{'kind': 'track', 'id': '42'},
    }),
    'download event missing job',
  );
  expectFormat(
    eventWith(<String, Object?>{
      ..._downloadChange('11', 'started', '42'),
      'extra': 1,
    }),
    'download event extra key',
  );
  expectFormat(
    eventWith(<String, Object?>{
      'kind': 'download',
      'job': 11,
      'phase': 'started',
      'item': <String, Object?>{'kind': 'track', 'id': '42'},
    }),
    'download event integer job',
  );
}
