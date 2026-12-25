import 'dart:async';
import 'dart:convert';

import 'client.dart';
import 'wire.dart';

// Controlled-transport tests for the API v1 local_file.* ops in the reusable
// v1 client and the strict wire decoder: every op's exact command JSON and
// reply parsing, the begin/verified/revoke/remove/restore/list semantics
// against a scripted host mirroring app/local_files.blood, every refusal
// code, malformed replies for each value shape, argument validation, attach
// gating and the absence of wire events. Mirrors app/wire_local_files.blood.
// Pure Dart with a scripted transport; no native bridge and no real files.
// Run with: dart probes/bridge/local_files_test.dart

var _checks = 0;

void _check(bool condition, String label) {
  _checks += 1;
  if (!condition) throw StateError('check failed: $label');
}

Future<void> main() async {
  await _beginLocalFile();
  await _verifyLocalFile();
  await _revokeRemove();
  await _restoreLocalFile();
  await _listLocalFiles();
  await _journey();
  await _refusals();
  await _errorPropagation();
  await _malformedBeginReplies();
  await _malformedLinkReplies();
  await _malformedIdReplies();
  await _malformedListReplies();
  await _noEvents();
  await _attachGating();
  await _argumentValidation();
  _wireShapeValidation();
  print('local files tests passed ($_checks checks)');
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

// --- Local file value builders (mirror app/wire_local_files.blood) ---

Map<String, Object?> _verification(String session, String serial) =>
    <String, Object?>{'session': session, 'serial': serial};

Map<String, Object?> _beginValue(String fileId, String session, String serial) =>
    <String, Object?>{
      'file_id': fileId,
      'verification': _verification(session, serial),
    };

Map<String, Object?> _linkedValue(String fileId) =>
    <String, Object?>{'file_id': fileId, 'linked': true};

Map<String, Object?> _idValue(String fileId) =>
    <String, Object?>{'file_id': fileId};

Map<String, Object?> _row(String fileId, String itemId, {String kind = 'track'}) =>
    <String, Object?>{
      'file_id': fileId,
      'item': <String, Object?>{'kind': kind, 'id': itemId},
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

/// Subscribes to [client.events] and records every delivered event.
class _EventTap {
  _EventTap(BridgeClient client) {
    client.events.listen((event) => events.add(event));
  }

  final List<BridgeEvent> events = <BridgeEvent>[];
}

Future<void> _flushEvents() => Future<void>.delayed(Duration.zero);

/// Asserts that [call] fails with a [BridgeRefusedException] carrying [code].
Future<void> _expectRefusal(
  String code,
  Future<Object?> Function() call,
  String label,
) async {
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

// ---------------------------------------------------------------------------
// Command shapes and reply parsing, one group per op
// ---------------------------------------------------------------------------

Future<void> _beginLocalFile() async {
  var calls = 0;
  final transport = _scriptedHost((command) async {
    if (command['op'] != 'local_file.begin') {
      throw StateError('unexpected op ${command['op']}');
    }
    calls += 1;
    final id = command['id'] as String;
    // A repeat begin on the same file mints a fresh serial (D34).
    return [
      _result(
        id,
        '6',
        'applied',
        change: null,
        value: _beginValue('11', '6', '$calls'),
      ),
    ];
  });
  final client = await _connected(transport);
  final item = ItemRef('track', '42');

  final begun = await client.beginLocalFile('11', item);
  final command = transport.sent.last;
  _checkEnvelope(command, 'local_file.begin');
  _check(
    _sameJson(_argsOf(command), <String, Object?>{
      'file_id': '11',
      'item': <String, Object?>{'kind': 'track', 'id': '42'},
    }),
    'local_file.begin args',
  );
  _check(begun.fileId == '11', 'begin fileId');
  _check(
    begun.verification == LocalFileVerification('6', '1'),
    'begin verification ticket',
  );
  _check(begun.verification.session == '6', 'begin ticket session');
  _check(begun.verification.serial == '1', 'begin ticket serial');
  _check(
    begun.toString().contains('LocalFileBeginResult'),
    'begin result toString',
  );

  // A repeat begin retires the previous ticket with a fresh serial.
  final again = await client.beginLocalFile('11', item);
  _check(again.verification.serial == '2', 're-begin fresh serial');
  _check(again.verification != begun.verification, 're-begin new ticket');
  client.detach();
}

Future<void> _verifyLocalFile() async {
  final transport = _scriptedHost((command) async {
    if (command['op'] != 'local_file.verified') {
      throw StateError('unexpected op ${command['op']}');
    }
    final id = command['id'] as String;
    return [
      _result(id, '6', 'applied', change: null, value: _linkedValue('11')),
    ];
  });
  final client = await _connected(transport);
  final ticket = LocalFileVerification('6', '1');

  final linked = await client.verifyLocalFile('11', ticket);
  final command = transport.sent.last;
  _checkEnvelope(command, 'local_file.verified');
  _check(
    _sameJson(_argsOf(command), <String, Object?>{
      'file_id': '11',
      'verification': <String, Object?>{'session': '6', 'serial': '1'},
    }),
    'local_file.verified args',
  );
  _check(linked.fileId == '11', 'verified fileId');
  _check(linked.linked, 'verified linked true');
  _check(
    linked == LocalFileLinkResult(fileId: '11', linked: true),
    'link result equality',
  );
  _check(
    linked.hashCode == LocalFileLinkResult(fileId: '11', linked: true).hashCode,
    'link result hashCode',
  );
  _check(linked.toString().contains('LocalFileLinkResult'), 'link toString');
  client.detach();
}

Future<void> _revokeRemove() async {
  final transport = _scriptedHost((command) async {
    final id = command['id'] as String;
    final op = command['op'] as String;
    if (op != 'local_file.revoke' && op != 'local_file.remove') {
      throw StateError('unexpected op $op');
    }
    final fileId = _argsOf(command)['file_id'] as String;
    // An unknown file ID is an idempotent noop that still replies the value.
    return [_result(id, '6', 'applied', change: null, value: _idValue(fileId))];
  });
  final client = await _connected(transport);

  final revoked = await client.revokeLocalFile('11');
  final revokeCommand = transport.sent.last;
  _checkEnvelope(revokeCommand, 'local_file.revoke');
  _check(
    _sameJson(_argsOf(revokeCommand), <String, Object?>{'file_id': '11'}),
    'local_file.revoke args',
  );
  _check(revoked == '11', 'revoke returns the confirmed file identity');

  final removed = await client.removeLocalFile('12');
  final removeCommand = transport.sent.last;
  _checkEnvelope(removeCommand, 'local_file.remove');
  _check(
    _sameJson(_argsOf(removeCommand), <String, Object?>{'file_id': '12'}),
    'local_file.remove args',
  );
  _check(removed == '12', 'remove returns the confirmed file identity');

  // Idempotent repeat on an unknown file answers the same value.
  final repeat = await client.revokeLocalFile('11');
  _check(repeat == '11', 'revoke repeat idempotent');
  client.detach();
}

Future<void> _restoreLocalFile() async {
  final transport = _scriptedHost((command) async {
    if (command['op'] != 'local_file.restore') {
      throw StateError('unexpected op ${command['op']}');
    }
    final id = command['id'] as String;
    return [
      _result(id, '6', 'applied', change: null, value: _linkedValue('11')),
    ];
  });
  final client = await _connected(transport);
  final item = ItemRef('track', '42');

  final restored = await client.restoreLocalFile('11', item);
  final command = transport.sent.last;
  _checkEnvelope(command, 'local_file.restore');
  _check(
    _sameJson(_argsOf(command), <String, Object?>{
      'file_id': '11',
      'item': <String, Object?>{'kind': 'track', 'id': '42'},
    }),
    'local_file.restore args',
  );
  _check(restored.fileId == '11' && restored.linked, 'restore linked');

  // Re-restoring the same link is an idempotent noop with the same reply.
  final repeat = await client.restoreLocalFile('11', item);
  _check(repeat == restored, 'restore repeat idempotent');
  client.detach();
}

Future<void> _listLocalFiles() async {
  final transport = _scriptedHost((command) async {
    if (command['op'] != 'local_file.list') {
      throw StateError('unexpected op ${command['op']}');
    }
    final id = command['id'] as String;
    final args = _argsOf(command);
    if (args['start'] == '0') {
      return [
        _result(
          id,
          '6',
          'applied',
          change: null,
          value: _listValue('3', '3', true, [
            _row('10', '10'),
            _row('11', '42'),
          ]),
        ),
      ];
    }
    return [
      _result(
        id,
        '6',
        'applied',
        change: null,
        value: _listValue('3', '3', false, [_row('20', '20')]),
      ),
    ];
  });
  final client = await _connected(transport);

  final page1 = await client.listLocalFiles(start: '0', limit: '2');
  _checkEnvelope(transport.sent.last, 'local_file.list');
  _check(
    _sameJson(_argsOf(transport.sent.last), <String, Object?>{
      'start': '0',
      'limit': '2',
    }),
    'list args without revision',
  );
  _check(page1.revision == '3', 'list revision');
  _check(page1.total == '3', 'list total');
  _check(page1.hasMore, 'list hasMore');
  _check(page1.rows.length == 2, 'list row count');
  final first = page1.rows[0];
  _check(first.fileId == '10', 'row fileId');
  _check(first.item.kind == 'track' && first.item.id == '10', 'row item');
  _check(
    first == LocalFileRow(fileId: '10', item: ItemRef('track', '10')),
    'row equality',
  );
  _check(
    first.hashCode ==
        LocalFileRow(fileId: '10', item: ItemRef('track', '10')).hashCode,
    'row hashCode',
  );
  _check(first.toString().contains('LocalFileRow'), 'row toString');
  _check(page1.rows[1].item.id == '42', 'second row item');

  // The revision-fenced continuation carries the revision arg.
  final page2 = await client.listLocalFiles(
    start: '2',
    limit: '2',
    revision: page1.revision,
  );
  _check(
    _sameJson(_argsOf(transport.sent.last), <String, Object?>{
      'start': '2',
      'limit': '2',
      'revision': '3',
    }),
    'list continuation args carry the revision',
  );
  _check(!page2.hasMore && page2.rows.length == 1, 'list terminal page');
  _check(page2.revision == '3' && page2.total == '3', 'list page 2 fields');
  _check(page2.rows.single.fileId == '20', 'list page 2 row');

  // The rows list is unmodifiable.
  var threw = false;
  try {
    page1.rows.add(LocalFileRow(fileId: '30', item: ItemRef('track', '30')));
  } on UnsupportedError {
    threw = true;
  }
  _check(threw, 'list rows unmodifiable');
  client.detach();
}

// ---------------------------------------------------------------------------
// Semantics against a scripted host mirroring app/local_files.blood
// ---------------------------------------------------------------------------

/// One pending verification ticket in the scripted registry.
class _PendingTicket {
  _PendingTicket(this.itemId, this.session, this.serial);

  final String itemId;
  final String session;
  final String serial;
}

/// A scripted host mirroring the Blood local file registry semantics in
/// app/local_files.blood and app/wire_local_files.blood: a per-scope serial
/// space shared across files, single-use tickets bound to the session scope,
/// track-only items, source-conflict owner preservation, idempotent
/// revoke/remove/restore, verified-only list rows sorted ascending by file
/// ID, and revision fencing on list continuations.
class _JourneyHost {
  _JourneyHost(this.session);

  final String session;
  var _serial = 0;
  var _revision = 0;
  final Map<String, _PendingTicket> _pending = <String, _PendingTicket>{};
  final Map<String, String> _linked = <String, String>{};

  Future<List<String>> handle(Map<String, Object?> command) async {
    final id = command['id'] as String;
    final op = command['op'] as String;
    final args = _argsOf(command);
    switch (op) {
      case 'local_file.begin':
        final fileId = args['file_id'] as String;
        final item = (args['item'] as Map).cast<String, Object?>();
        if (item['kind'] != 'track') {
          return [_result(id, session, 'refused', refusal: 'invalid_item')];
        }
        _serial += 1;
        _pending[fileId] = _PendingTicket(
          item['id'] as String,
          session,
          '$_serial',
        );
        _revision += 1;
        return [
          _result(
            id,
            session,
            'applied',
            change: null,
            value: _beginValue(fileId, session, '$_serial'),
          ),
        ];
      case 'local_file.verified':
        final fileId = args['file_id'] as String;
        final verification =
            (args['verification'] as Map).cast<String, Object?>();
        final ticket = _pending[fileId];
        if (ticket == null ||
            ticket.session != verification['session'] ||
            ticket.serial != verification['serial']) {
          return [
            _result(id, session, 'refused', refusal: 'stale_verification'),
          ];
        }
        final owner = _linked[fileId];
        if (owner != null && owner != ticket.itemId) {
          return [_result(id, session, 'refused', refusal: 'source_conflict')];
        }
        _linked[fileId] = ticket.itemId;
        _pending.remove(fileId);
        _revision += 1;
        return [
          _result(id, session, 'applied', change: null, value: _linkedValue(fileId)),
        ];
      case 'local_file.revoke':
      case 'local_file.remove':
        final fileId = args['file_id'] as String;
        final hadPending = _pending.remove(fileId) != null;
        final hadLinked = _linked.remove(fileId) != null;
        if (hadPending || hadLinked) _revision += 1;
        return [
          _result(id, session, 'applied', change: null, value: _idValue(fileId)),
        ];
      case 'local_file.restore':
        final fileId = args['file_id'] as String;
        final item = (args['item'] as Map).cast<String, Object?>();
        if (item['kind'] != 'track') {
          return [_result(id, session, 'refused', refusal: 'invalid_item')];
        }
        final itemId = item['id'] as String;
        final owner = _linked[fileId];
        if (owner != null) {
          if (owner != itemId) {
            return [_result(id, session, 'refused', refusal: 'source_conflict')];
          }
          // Already linked to the same item: idempotent, no revision bump.
          return [
            _result(id, session, 'applied', change: null, value: _linkedValue(fileId)),
          ];
        }
        _serial += 1;
        _linked[fileId] = itemId;
        _revision += 1;
        return [
          _result(id, session, 'applied', change: null, value: _linkedValue(fileId)),
        ];
      case 'local_file.list':
        final revisionArg = args['revision'];
        if (revisionArg != null && revisionArg != '$_revision') {
          return [_result(id, session, 'refused', refusal: 'stale_revision')];
        }
        final start = int.parse(args['start'] as String);
        final limit = int.parse(args['limit'] as String);
        final ids = _linked.keys.toList()
          ..sort((a, b) => BigInt.parse(a).compareTo(BigInt.parse(b)));
        final total = ids.length;
        final cap = limit < 128 ? limit : 128;
        final rows = <Map<String, Object?>>[];
        var i = start;
        while (i < total && rows.length < cap) {
          final fileId = ids[i];
          rows.add(_row(fileId, _linked[fileId]!));
          i += 1;
        }
        return [
          _result(
            id,
            session,
            'applied',
            change: null,
            value: _listValue('$_revision', '$total', i < total, rows),
          ),
        ];
      default:
        throw StateError('unexpected op $op');
    }
  }
}

Future<void> _journey() async {
  final host = _JourneyHost('6');
  final transport = _scriptedHost(host.handle);
  final client = await _connected(transport);
  final tap = _EventTap(client);
  final item = ItemRef('track', '42');

  // begin mints a ticket; nothing is linked yet (D31).
  final begun = await client.beginLocalFile('11', item);
  _check(
    begun.verification == LocalFileVerification('6', '1'),
    'journey begin ticket',
  );
  var page = await client.listLocalFiles(start: '0', limit: '10');
  _check(page.total == '0', 'journey begin leaves the list empty');
  _check(page.revision == '1', 'journey begin advances the revision');

  // verified links the file to its item.
  final linked = await client.verifyLocalFile('11', begun.verification);
  _check(linked.linked, 'journey verified links');
  page = await client.listLocalFiles(start: '0', limit: '10');
  _check(page.total == '1' && page.revision == '2', 'journey verified revision');
  _check(
    page.rows.length == 1 &&
        page.rows[0].fileId == '11' &&
        page.rows[0].item.id == '42',
    'journey list row',
  );

  // Replaying the consumed ticket is stale (D34).
  await _expectRefusal(
    'stale_verification',
    () => client.verifyLocalFile('11', begun.verification),
    'journey ticket replay',
  );

  // A re-begin retires the previous ticket with a fresh serial.
  final rebegun = await client.beginLocalFile('11', ItemRef('track', '77'));
  _check(rebegun.verification.serial == '2', 'journey re-begin serial');
  await _expectRefusal(
    'stale_verification',
    () => client.verifyLocalFile('11', begun.verification),
    'journey retired ticket',
  );

  // Verifying under a different item than the live owner conflicts and
  // preserves the owner (D31); the pending ticket survives.
  await _expectRefusal(
    'source_conflict',
    () => client.verifyLocalFile('11', rebegun.verification),
    'journey verify conflict',
  );
  page = await client.listLocalFiles(start: '0', limit: '10');
  _check(page.rows[0].item.id == '42', 'journey owner preserved');
  _check(page.revision == '3', 'journey conflict leaves the revision');

  // revoke unlinks and drops the pending ticket.
  final revoked = await client.revokeLocalFile('11');
  _check(revoked == '11', 'journey revoke identity');
  page = await client.listLocalFiles(start: '0', limit: '10');
  _check(page.total == '0' && page.revision == '4', 'journey revoke revision');

  // A repeat revoke on the unknown file is an idempotent noop: same reply,
  // no revision bump.
  await client.revokeLocalFile('11');
  page = await client.listLocalFiles(start: '0', limit: '10');
  _check(page.revision == '4', 'journey revoke repeat no bump');

  // The dropped ticket can never verify.
  await _expectRefusal(
    'stale_verification',
    () => client.verifyLocalFile('11', rebegun.verification),
    'journey dropped ticket',
  );

  // Revision fencing on list continuations.
  await _expectRefusal(
    'stale_revision',
    () => client.listLocalFiles(start: '0', limit: '10', revision: '2'),
    'journey stale list revision',
  );
  page = await client.listLocalFiles(start: '0', limit: '10', revision: '4');
  _check(page.revision == '4' && page.total == '0', 'journey fenced read');

  // restore re-registers a host-re-verified copy in one op (D59).
  final restored = await client.restoreLocalFile('11', item);
  _check(restored.linked, 'journey restore links');
  page = await client.listLocalFiles(start: '0', limit: '10');
  _check(page.total == '1' && page.revision == '5', 'journey restore revision');

  // Re-restoring the same link is idempotent: same reply, no bump.
  await client.restoreLocalFile('11', item);
  page = await client.listLocalFiles(start: '0', limit: '10');
  _check(page.revision == '5', 'journey restore repeat no bump');

  // Restoring under a different item than the live owner refuses.
  await _expectRefusal(
    'source_conflict',
    () => client.restoreLocalFile('11', ItemRef('track', '77')),
    'journey restore conflict',
  );

  // Non-track items refuse on begin and restore.
  await _expectRefusal(
    'invalid_item',
    () => client.beginLocalFile('12', ItemRef('album', '42')),
    'journey begin album',
  );
  await _expectRefusal(
    'invalid_item',
    () => client.restoreLocalFile('12', ItemRef('album', '42')),
    'journey restore album',
  );

  // Link out of ascending order and page through the sorted rows.
  await client.restoreLocalFile('30', ItemRef('track', '40'));
  await client.restoreLocalFile('10', ItemRef('track', '10'));
  await client.restoreLocalFile('20', ItemRef('track', '20'));
  page = await client.listLocalFiles(start: '0', limit: '2');
  _check(page.total == '4' && page.hasMore, 'journey page 1 continuation');
  _check(
    page.rows.map((row) => row.fileId).join(',') == '10,11',
    'journey page 1 ascending rows',
  );
  final revision = page.revision;
  final page2 = await client.listLocalFiles(
    start: '2',
    limit: '2',
    revision: revision,
  );
  _check(
    page2.rows.map((row) => row.fileId).join(',') == '20,30' && !page2.hasMore,
    'journey page 2 terminal rows',
  );
  _check(page2.revision == revision, 'journey continuation revision stable');

  // remove is the core alias of revoke.
  final removed = await client.removeLocalFile('20');
  _check(removed == '20', 'journey remove identity');
  page = await client.listLocalFiles(start: '0', limit: '10');
  _check(
    page.rows.map((row) => row.fileId).join(',') == '10,11,30',
    'journey remove unlinks',
  );

  // No wire events are emitted for any local_file op.
  await _flushEvents();
  _check(tap.events.isEmpty, 'journey emits no wire events');
  client.detach();
}

// ---------------------------------------------------------------------------
// Refusals and error propagation
// ---------------------------------------------------------------------------

Future<void> _refusals() async {
  var refusal = 'stale_verification';
  final transport = _scriptedHost((command) async {
    return [
      _result(command['id'] as String, '6', 'refused', refusal: refusal),
    ];
  });
  final client = await _connected(transport);
  final ticket = LocalFileVerification('6', '1');
  final item = ItemRef('track', '42');

  Future<void> expectRefusal(
    String code,
    Future<Object?> Function() call,
    String label,
  ) async {
    refusal = code;
    await _expectRefusal(code, call, label);
  }

  await expectRefusal(
    'stale_verification',
    () => client.verifyLocalFile('11', ticket),
    'verified stale ticket',
  );
  await expectRefusal(
    'source_conflict',
    () => client.verifyLocalFile('11', ticket),
    'verified conflict',
  );
  await expectRefusal(
    'source_conflict',
    () => client.restoreLocalFile('11', item),
    'restore conflict',
  );
  await expectRefusal(
    'verification_exhausted',
    () => client.beginLocalFile('11', item),
    'begin exhausted',
  );
  await expectRefusal(
    'invalid_item',
    () => client.beginLocalFile('11', item),
    'begin item',
  );
  await expectRefusal(
    'invalid_item',
    () => client.restoreLocalFile('11', item),
    'restore item',
  );
  await expectRefusal(
    'stale_revision',
    () => client.listLocalFiles(start: '0', limit: '10', revision: '1'),
    'list stale revision',
  );
  await expectRefusal(
    'stale_client',
    () => client.listLocalFiles(start: '0', limit: '10'),
    'list stale client',
  );
  await expectRefusal(
    'stale_client',
    () => client.beginLocalFile('11', item),
    'begin stale client',
  );
  await expectRefusal(
    'stale_client',
    () => client.revokeLocalFile('11'),
    'revoke stale client',
  );
  await expectRefusal(
    'stale_client',
    () => client.removeLocalFile('11'),
    'remove stale client',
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
          _result(id, '6', 'applied', change: null, value: _idValue('11')),
        ];
    }
  });
  final client = await _connected(transport);

  var caught = Object();
  try {
    await client.revokeLocalFile('11');
  } catch (error) {
    caught = error;
  }
  _check(caught is BridgeFailedException, 'failed status propagates');
  _check((caught as BridgeFailedException).code == 'not_ready', 'failed code');

  mode = 'error';
  caught = Object();
  try {
    await client.revokeLocalFile('11');
  } catch (error) {
    caught = error;
  }
  _check(caught is BridgeErrorException, 'error envelope propagates');
  _check((caught as BridgeErrorException).code == 'unknown_op', 'error code');

  mode = 'transport';
  caught = Object();
  try {
    await client.revokeLocalFile('11');
  } catch (error) {
    caught = error;
  }
  _check(caught is BridgeTransportException, 'transport error propagates');

  mode = 'good';
  final confirmed = await client.revokeLocalFile('11');
  _check(confirmed == '11', 'call after errors works');
  client.detach();
}

// ---------------------------------------------------------------------------
// Malformed replies, one group per op shape
// ---------------------------------------------------------------------------

Future<void> _malformedBeginReplies() async {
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
      await client.beginLocalFile('11', item);
    } catch (error) {
      caught = error;
    }
    _check(
      caught is BridgeProtocolException,
      'malformed begin reply refused: $label (got $caught)',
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
      ..._beginValue('11', '6', '1'),
      'extra': 1,
    }),
    'value extra key',
  );
  await expectProtocol(
    appliedWith(<String, Object?>{'file_id': '11'}),
    'value missing verification',
  );
  await expectProtocol(
    appliedWith(<String, Object?>{
      'verification': _verification('6', '1'),
    }),
    'value missing file_id',
  );
  await expectProtocol(
    appliedWith(<String, Object?>{
      'file_id': 11,
      'verification': _verification('6', '1'),
    }),
    'value integer file_id',
  );
  await expectProtocol(
    appliedWith(_beginValue('011', '6', '1')),
    'value leading-zero file_id',
  );
  await expectProtocol(
    appliedWith(_beginValue('18446744073709551616', '6', '1')),
    'value overflowing file_id',
  );
  await expectProtocol(
    appliedWith(<String, Object?>{
      'file_id': '11',
      'verification': <String, Object?>{'session': '6'},
    }),
    'ticket missing serial',
  );
  await expectProtocol(
    appliedWith(<String, Object?>{
      'file_id': '11',
      'verification': <String, Object?>{
        'session': '6',
        'serial': '1',
        'extra': 1,
      },
    }),
    'ticket extra key',
  );
  await expectProtocol(
    appliedWith(<String, Object?>{
      'file_id': '11',
      'verification': '6:1',
    }),
    'ticket not an object',
  );
  await expectProtocol(
    appliedWith(_beginValue('11', '06', '1')),
    'ticket leading-zero session',
  );
  await expectProtocol(
    appliedWith(_beginValue('11', '6', '1.5')),
    'ticket non-digit serial',
  );
  await expectProtocol(
    appliedWith(_beginValue('12', '6', '1')),
    'reply file_id mismatch',
  );
  // Well-formed shapes of the wrong op are refused by the per-op check.
  await expectProtocol(
    appliedWith(_linkedValue('11')),
    'reply carrying a linked-shaped value',
  );
  await expectProtocol(
    appliedWith(_idValue('11')),
    'reply carrying an id-shaped value',
  );
  await expectProtocol(
    appliedWith(_listValue('1', '0', false, <Object?>[])),
    'reply carrying a list-shaped value',
  );
  // Unexpected change content: every local_file result carries change null.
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
        value: _beginValue('11', '6', '1'),
      ),
    ],
    'reply with a non-null change',
  );
  client.detach();
}

Future<void> _malformedLinkReplies() async {
  late Future<List<String>> Function(Map<String, Object?> command) responder;
  final transport = _scriptedHost((command) => responder(command));
  final client = await _connected(transport);
  final item = ItemRef('track', '42');
  final ticket = LocalFileVerification('6', '1');

  String idOf(Map<String, Object?> command) => command['id'] as String;

  Future<List<String>> Function(Map<String, Object?>) appliedWith(Object? value) =>
      (command) async => [
        _result(idOf(command), '6', 'applied', change: null, value: value),
      ];

  Future<void> battery(
    Future<Object?> Function() call,
    String op,
  ) async {
    Future<void> expectProtocol(
      Future<List<String>> Function(Map<String, Object?> command) script,
      String label,
    ) async {
      responder = script;
      var caught = Object();
      try {
        await call();
      } catch (error) {
        caught = error;
      }
      _check(
        caught is BridgeProtocolException,
        'malformed $op reply refused: $label (got $caught)',
      );
    }

    await expectProtocol(
      (command) async => [_result(idOf(command), '6', 'applied', change: null)],
      'reply without a value',
    );
    await expectProtocol(
      appliedWith(<String, Object?>{
        ..._linkedValue('11'),
        'extra': 1,
      }),
      'value extra key',
    );
    await expectProtocol(
      appliedWith(<String, Object?>{'file_id': '11'}),
      'value missing linked',
    );
    await expectProtocol(
      appliedWith(<String, Object?>{'file_id': '11', 'linked': false}),
      'value linked false',
    );
    await expectProtocol(
      appliedWith(<String, Object?>{'file_id': '11', 'linked': 'true'}),
      'value linked string',
    );
    await expectProtocol(
      appliedWith(<String, Object?>{'file_id': 11, 'linked': true}),
      'value integer file_id',
    );
    await expectProtocol(
      appliedWith(_linkedValue('011')),
      'value leading-zero file_id',
    );
    await expectProtocol(
      appliedWith(_linkedValue('18446744073709551616')),
      'value overflowing file_id',
    );
    await expectProtocol(
      appliedWith(_linkedValue('12')),
      'reply file_id mismatch',
    );
    // Well-formed shapes of the wrong op are refused by the per-op check.
    await expectProtocol(
      appliedWith(_beginValue('11', '6', '1')),
      'reply carrying a begin-shaped value',
    );
    await expectProtocol(
      appliedWith(_idValue('11')),
      'reply carrying an id-shaped value',
    );
    await expectProtocol(
      appliedWith(_listValue('1', '0', false, <Object?>[])),
      'reply carrying a list-shaped value',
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
          value: _linkedValue('11'),
        ),
      ],
      'reply with a non-null change',
    );
  }

  await battery(() => client.verifyLocalFile('11', ticket), 'local_file.verified');
  await battery(() => client.restoreLocalFile('11', item), 'local_file.restore');
  client.detach();
}

Future<void> _malformedIdReplies() async {
  late Future<List<String>> Function(Map<String, Object?> command) responder;
  final transport = _scriptedHost((command) => responder(command));
  final client = await _connected(transport);

  String idOf(Map<String, Object?> command) => command['id'] as String;

  Future<List<String>> Function(Map<String, Object?>) appliedWith(Object? value) =>
      (command) async => [
        _result(idOf(command), '6', 'applied', change: null, value: value),
      ];

  Future<void> battery(
    Future<Object?> Function() call,
    String op,
  ) async {
    Future<void> expectProtocol(
      Future<List<String>> Function(Map<String, Object?> command) script,
      String label,
    ) async {
      responder = script;
      var caught = Object();
      try {
        await call();
      } catch (error) {
        caught = error;
      }
      _check(
        caught is BridgeProtocolException,
        'malformed $op reply refused: $label (got $caught)',
      );
    }

    await expectProtocol(
      (command) async => [_result(idOf(command), '6', 'applied', change: null)],
      'reply without a value',
    );
    await expectProtocol(
      appliedWith(<String, Object?>{'file_id': '11', 'extra': 1}),
      'value extra key',
    );
    await expectProtocol(
      appliedWith(<String, Object?>{'file_id': 11}),
      'value integer file_id',
    );
    await expectProtocol(
      appliedWith(_idValue('011')),
      'value leading-zero file_id',
    );
    await expectProtocol(
      appliedWith(_idValue('18446744073709551616')),
      'value overflowing file_id',
    );
    await expectProtocol(
      appliedWith(_idValue('12')),
      'reply file_id mismatch',
    );
    // Well-formed shapes of the wrong op are refused by the per-op check.
    await expectProtocol(
      appliedWith(_linkedValue('11')),
      'reply carrying a linked-shaped value',
    );
    await expectProtocol(
      appliedWith(_beginValue('11', '6', '1')),
      'reply carrying a begin-shaped value',
    );
    await expectProtocol(
      appliedWith(_listValue('1', '0', false, <Object?>[])),
      'reply carrying a list-shaped value',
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
          value: _idValue('11'),
        ),
      ],
      'reply with a non-null change',
    );
  }

  await battery(() => client.revokeLocalFile('11'), 'local_file.revoke');
  await battery(() => client.removeLocalFile('11'), 'local_file.remove');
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
      await client.listLocalFiles(
        start: '0',
        limit: '10',
        revision: revision,
      );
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
  await expectProtocol(appliedWith('nope'), 'value not an object');
  await expectProtocol(
    appliedWith(<String, Object?>{
      ..._listValue('1', '0', false, <Object?>[]),
      'extra': 1,
    }),
    'value extra key',
  );
  await expectProtocol(
    appliedWith(<String, Object?>{
      'total': '0',
      'has_more': false,
      'rows': <Object?>[],
    }),
    'value missing revision',
  );
  await expectProtocol(
    appliedWith(<String, Object?>{
      'revision': '1',
      'has_more': false,
      'rows': <Object?>[],
    }),
    'value missing total',
  );
  await expectProtocol(
    appliedWith(<String, Object?>{
      'revision': '1',
      'total': '0',
      'rows': <Object?>[],
    }),
    'value missing has_more',
  );
  await expectProtocol(
    appliedWith(<String, Object?>{
      'revision': '1',
      'total': '0',
      'has_more': false,
    }),
    'value missing rows',
  );
  await expectProtocol(
    appliedWith(<String, Object?>{
      'revision': '1',
      'total': '0',
      'has_more': 'false',
      'rows': <Object?>[],
    }),
    'value has_more not a boolean',
  );
  await expectProtocol(
    appliedWith(<String, Object?>{
      'revision': '1',
      'total': '0',
      'has_more': false,
      'rows': 'none',
    }),
    'value rows not an array',
  );
  await expectProtocol(
    appliedWith(_listValue('1', '1', false, ['nope'])),
    'row not an object',
  );
  await expectProtocol(
    appliedWith(_listValue('1', '1', false, [
      <String, Object?>{
        ..._row('10', '10'),
        'extra': 1,
      },
    ])),
    'row extra key',
  );
  await expectProtocol(
    appliedWith(_listValue('1', '1', false, [
      <String, Object?>{
        'item': <String, Object?>{'kind': 'track', 'id': '10'},
      },
    ])),
    'row missing file_id',
  );
  await expectProtocol(
    appliedWith(_listValue('1', '1', false, [
      <String, Object?>{'file_id': '10'},
    ])),
    'row missing item',
  );
  await expectProtocol(
    appliedWith(_listValue('1', '1', false, [
      <String, Object?>{
        'file_id': 10,
        'item': <String, Object?>{'kind': 'track', 'id': '10'},
      },
    ])),
    'row integer file_id',
  );
  await expectProtocol(
    appliedWith(_listValue('1', '1', false, [_row('011', '10')])),
    'row leading-zero file_id',
  );
  await expectProtocol(
    appliedWith(_listValue('1', '1', false, [_row('10', '010')])),
    'row leading-zero item id',
  );
  await expectProtocol(
    appliedWith(_listValue('1', '1', false, [_row('10', '10', kind: 'album')])),
    'row non-track item',
  );
  await expectProtocol(
    appliedWith(_listValue('1', '1', false, [
      <String, Object?>{
        'file_id': '10',
        'item': <String, Object?>{
          'kind': 'track',
          'id': '10',
          'extra': 1,
        },
      },
    ])),
    'row item extra key',
  );
  // Rows must be sorted ascending by file ID with no duplicates.
  await expectProtocol(
    appliedWith(_listValue('1', '2', false, [_row('20', '20'), _row('10', '10')])),
    'rows descending',
  );
  await expectProtocol(
    appliedWith(_listValue('1', '2', false, [_row('10', '10'), _row('10', '10')])),
    'rows duplicate file_id',
  );
  // A fenced continuation must answer the requested revision.
  await expectProtocol(
    appliedWith(_listValue('6', '0', false, <Object?>[])),
    'revision mismatch when fenced',
    revision: '5',
  );
  // Well-formed shapes of the wrong op are refused by the per-op check.
  await expectProtocol(
    appliedWith(_beginValue('11', '6', '1')),
    'reply carrying a begin-shaped value',
  );
  await expectProtocol(
    appliedWith(_linkedValue('11')),
    'reply carrying a linked-shaped value',
  );
  await expectProtocol(
    appliedWith(<String, Object?>{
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
    'reply carrying saved-page rows',
  );
  await expectProtocol(
    appliedWith(<String, Object?>{
      'revision': '1',
      'total': '1',
      'has_more': false,
      'rows': [
        <String, Object?>{
          'job': '11',
          'source_id': '101',
          'item': <String, Object?>{'kind': 'track', 'id': '42'},
          'phase': 'active',
          'bytes': '512',
        },
      ],
    }),
    'reply carrying download-list rows',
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

// ---------------------------------------------------------------------------
// No wire events for local_file.* ops
// ---------------------------------------------------------------------------

Future<void> _noEvents() async {
  late Future<List<String>> Function(Map<String, Object?> command) responder;
  final transport = _scriptedHost((command) => responder(command));
  final client = await _connected(transport);
  final tap = _EventTap(client);
  final item = ItemRef('track', '42');
  final ticket = LocalFileVerification('6', '1');

  String idOf(Map<String, Object?> command) => command['id'] as String;

  // A well-formed event arriving with any local_file reply fails the request
  // and is never emitted.
  final eventLine = _eventLine('6', '1', <String, Object?>{
    'kind': 'favorite',
    'item': <String, Object?>{'kind': 'track', 'id': '42'},
  });

  Future<void> expectEventRefused(
    Future<Object?> Function() call,
    Object? value,
    String label,
  ) async {
    responder = (command) async => [
      _result(idOf(command), '6', 'applied', change: null, value: value),
      eventLine,
    ];
    var caught = Object();
    try {
      await call();
    } catch (error) {
      caught = error;
    }
    _check(
      caught is BridgeProtocolException,
      'event with reply refused: $label (got $caught)',
    );
  }

  await expectEventRefused(
    () => client.beginLocalFile('11', item),
    _beginValue('11', '6', '1'),
    'begin',
  );
  await expectEventRefused(
    () => client.verifyLocalFile('11', ticket),
    _linkedValue('11'),
    'verified',
  );
  await expectEventRefused(
    () => client.revokeLocalFile('11'),
    _idValue('11'),
    'revoke',
  );
  await expectEventRefused(
    () => client.removeLocalFile('11'),
    _idValue('11'),
    'remove',
  );
  await expectEventRefused(
    () => client.restoreLocalFile('11', item),
    _linkedValue('11'),
    'restore',
  );
  await expectEventRefused(
    () => client.listLocalFiles(start: '0', limit: '10'),
    _listValue('1', '0', false, <Object?>[]),
    'list',
  );
  await _flushEvents();
  _check(tap.events.isEmpty, 'no event emitted for refused local_file ops');

  // Successful ops emit nothing either.
  responder = (command) async {
    final id = idOf(command);
    switch (command['op'] as String) {
      case 'local_file.begin':
        return [
          _result(id, '6', 'applied', change: null, value: _beginValue('11', '6', '1')),
        ];
      case 'local_file.verified':
      case 'local_file.restore':
        return [
          _result(id, '6', 'applied', change: null, value: _linkedValue('11')),
        ];
      case 'local_file.revoke':
      case 'local_file.remove':
        return [
          _result(id, '6', 'applied', change: null, value: _idValue('11')),
        ];
      case 'local_file.list':
        return [
          _result(
            id,
            '6',
            'applied',
            change: null,
            value: _listValue('1', '0', false, <Object?>[]),
          ),
        ];
      default:
        throw StateError('unexpected op ${command['op']}');
    }
  };
  await client.beginLocalFile('11', item);
  await client.verifyLocalFile('11', ticket);
  await client.revokeLocalFile('11');
  await client.removeLocalFile('11');
  await client.restoreLocalFile('11', item);
  await client.listLocalFiles(start: '0', limit: '10');
  await _flushEvents();
  _check(tap.events.isEmpty, 'successful local_file ops emit no events');
  client.detach();
}

// ---------------------------------------------------------------------------
// Attach gating and argument validation
// ---------------------------------------------------------------------------

Future<void> _attachGating() async {
  final transport = _scriptedHost(
    (command) async => throw StateError('no operation expected'),
  );
  final client = BridgeClient(transport.exchange);
  final item = ItemRef('track', '42');
  final ticket = LocalFileVerification('6', '1');
  final ops = <String, Future<Object?> Function()>{
    'beginLocalFile': () => client.beginLocalFile('11', item),
    'verifyLocalFile': () => client.verifyLocalFile('11', ticket),
    'revokeLocalFile': () => client.revokeLocalFile('11'),
    'removeLocalFile': () => client.removeLocalFile('11'),
    'restoreLocalFile': () => client.restoreLocalFile('11', item),
    'listLocalFiles': () => client.listLocalFiles(start: '0', limit: '10'),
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
  final item = ItemRef('track', '42');
  final ticket = LocalFileVerification('6', '1');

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
    () => client.beginLocalFile('011', item),
    'begin file_id leading zero',
  );
  await expectArgument(() => client.beginLocalFile('', item), 'begin file_id empty');
  await expectArgument(() => client.beginLocalFile('-1', item), 'begin file_id negative');
  await expectArgument(
    () => client.beginLocalFile('18446744073709551616', item),
    'begin file_id overflow',
  );
  await expectArgument(
    () => client.beginLocalFile('11', ItemRef('track', '042')),
    'begin item id leading zero',
  );
  await expectArgument(
    () => client.beginLocalFile('11', ItemRef('artist', '42')),
    'begin item kind outside the item kinds',
  );
  await expectArgument(
    () => client.verifyLocalFile('011', ticket),
    'verified file_id leading zero',
  );
  await expectArgument(
    () => client.verifyLocalFile('11', LocalFileVerification('06', '1')),
    'verified ticket session leading zero',
  );
  await expectArgument(
    () => client.verifyLocalFile('11', LocalFileVerification('6', '')),
    'verified ticket serial empty',
  );
  await expectArgument(
    () => client.verifyLocalFile(
      '11',
      LocalFileVerification('6', '18446744073709551616'),
    ),
    'verified ticket serial overflow',
  );
  await expectArgument(
    () => client.revokeLocalFile('0x11'),
    'revoke file_id non-digit',
  );
  await expectArgument(() => client.removeLocalFile(''), 'remove file_id empty');
  await expectArgument(
    () => client.restoreLocalFile('11 ', item),
    'restore file_id trailing space',
  );
  await expectArgument(
    () => client.restoreLocalFile('11', ItemRef('track', '')),
    'restore item id empty',
  );
  await expectArgument(
    () => client.listLocalFiles(start: '00', limit: '10'),
    'list start leading zero',
  );
  await expectArgument(
    () => client.listLocalFiles(start: '0', limit: ''),
    'list limit empty',
  );
  await expectArgument(
    () => client.listLocalFiles(start: '0', limit: '10', revision: 'x'),
    'list revision non-digit',
  );
  await expectArgument(
    () => client.listLocalFiles(start: '0', limit: '10', revision: '01'),
    'list revision leading zero',
  );

  // Value type semantics.
  _check(
    LocalFileVerification('6', '1') == LocalFileVerification('6', '1'),
    'ticket equality',
  );
  _check(
    LocalFileVerification('6', '1') != LocalFileVerification('6', '2'),
    'ticket inequality',
  );
  _check(
    LocalFileVerification('6', '1').hashCode ==
        LocalFileVerification('6', '1').hashCode,
    'ticket hashCode',
  );
  _check(LocalFileVerification('6', '1').toString() == '6:1', 'ticket toString');
  _check(
    LocalFileLinkResult(fileId: '11', linked: true) !=
        LocalFileLinkResult(fileId: '11', linked: false),
    'link result inequality',
  );
  _check(
    LocalFileRow(fileId: '11', item: item) !=
        LocalFileRow(fileId: '12', item: item),
    'row inequality',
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

  // Every local_file value shape decodes.
  expectOk(replyWith(_beginValue('11', '6', '1')), 'begin value');
  expectOk(replyWith(_linkedValue('11')), 'linked value');
  expectOk(replyWith(_idValue('11')), 'id value');
  expectOk(
    replyWith(_listValue('3', '3', true, [
      _row('10', '10'),
      _row('11', '42'),
      _row('20', '20'),
    ])),
    'list value with ascending rows',
  );
  expectOk(replyWith(_listValue('1', '0', false, <Object?>[])), 'empty list value');
  _check(accepted == 5, 'wire accepted every local_file shape');

  // Malformed local_file values are refused.
  expectFormat(
    replyWith(<String, Object?>{
      ..._beginValue('11', '6', '1'),
      'extra': 1,
    }),
    'begin value extra key',
  );
  expectFormat(
    replyWith(<String, Object?>{
      'file_id': '11',
      'verification': <String, Object?>{'session': '6'},
    }),
    'ticket missing serial',
  );
  expectFormat(
    replyWith(<String, Object?>{
      'file_id': '11',
      'verification': <String, Object?>{
        'session': '6',
        'serial': '1',
        'extra': 1,
      },
    }),
    'ticket extra key',
  );
  expectFormat(replyWith(_beginValue('011', '6', '1')), 'begin leading-zero file_id');
  expectFormat(
    replyWith(_beginValue('11', '6', '18446744073709551616')),
    'ticket overflowing serial',
  );
  expectFormat(
    replyWith(<String, Object?>{'file_id': '11', 'linked': false}),
    'linked false',
  );
  expectFormat(
    replyWith(<String, Object?>{'file_id': '11', 'linked': 'true'}),
    'linked string',
  );
  expectFormat(
    replyWith(<String, Object?>{
      ..._linkedValue('11'),
      'extra': 1,
    }),
    'linked value extra key',
  );
  expectFormat(replyWith(_idValue('011')), 'id value leading-zero file_id');
  expectFormat(
    replyWith(<String, Object?>{'file_id': '11', 'extra': 1}),
    'id value extra key',
  );
  expectFormat(
    replyWith(_listValue('1', '1', false, [_row('10', '10', kind: 'album')])),
    'list non-track item',
  );
  expectFormat(
    replyWith(_listValue('1', '2', false, [_row('20', '20'), _row('10', '10')])),
    'list descending rows',
  );
  expectFormat(
    replyWith(_listValue('1', '2', false, [_row('10', '10'), _row('10', '10')])),
    'list duplicate rows',
  );
  expectFormat(
    replyWith(_listValue('1', '1', false, [
      <String, Object?>{
        ..._row('10', '10'),
        'extra': 1,
      },
    ])),
    'list row extra key',
  );
  expectFormat(
    replyWith(<String, Object?>{
      'revision': '1',
      'total': '1',
      'has_more': 'false',
      'rows': [_row('10', '10')],
    }),
    'list has_more not a boolean',
  );
  expectFormat(
    replyWith(<String, Object?>{
      ..._listValue('1', '0', false, <Object?>[]),
      'extra': 1,
    }),
    'list value extra key',
  );

  // Non-regression: pre-existing shapes still route to their own validators.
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
          'job': '11',
          'source_id': '101',
          'item': <String, Object?>{'kind': 'track', 'id': '42'},
          'phase': 'active',
          'bytes': '512',
        },
      ],
    }),
    'download list regression',
  );
  expectOk(
    replyWith(<String, Object?>{
      'job': '11',
      'source_id': '101',
      'attempt': <String, Object?>{'job': '11', 'serial': '1'},
      'phase': 'active',
    }),
    'download start regression',
  );
  expectOk(
    replyWith(<String, Object?>{
      'revision': '1',
      'total': '1',
      'has_more': false,
      'rows': [
        <String, Object?>{
          'entry': <String, Object?>{'session': '6', 'serial': '1'},
          'track_id': '42',
        },
      ],
      'selected': null,
      'active': null,
    }),
    'queue page regression',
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
  expectOk(replyWith(_attachValue('6', '1')), 'attach regression');
  expectOk(
    replyWith(<String, Object?>{
      'lyrics_status': 'pending',
      'received_bytes': '0',
    }),
    'lyrics regression',
  );
  expectOk(
    replyWith(<String, Object?>{
      'language': 'en',
      'theme': 'system',
      'region': 'US',
      'disabled_providers': <Object?>[],
    }),
    'settings regression',
  );
  expectOk(
    replyWith(<String, Object?>{
      'total': '1',
      'items': [
        <String, Object?>{'kind': 'track', 'id': '42'},
      ],
    }),
    'history regression',
  );
  _check(accepted == 5 + 10, 'wire accepted every pre-existing shape');
}
