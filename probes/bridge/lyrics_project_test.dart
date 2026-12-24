import 'dart:async';
import 'dart:convert';

import 'client.dart';
import 'wire.dart';

// Controlled-transport tests for `lyrics.project` streaming in the reusable
// v1 client: chunking under the 4096-byte command limit with a maximal
// envelope, Unicode-safe split points, cumulative UTF-8 byte offsets, reply
// validation, overlap rejection and error propagation. Pure Dart with a
// scripted transport; no native bridge and no real music. Run with:
// dart probes/bridge/lyrics_project_test.dart

Future<void> main() async {
  await _singleChunkSynced();
  await _singleChunkPlain();
  await _finalUnavailableReturnsFalse();
  await _emptyTextSendsOneFinalChunk();
  await _multiChunkAscii();
  await _escapedSizeChunking();
  await _unicodeBoundaries();
  await _maximalEnvelopeFits();
  await _capEnforced();
  await _overlapRejected();
  await _errorPropagation();
  await _protocolViolations();
  _wireShapeValidation();
  await _requiresAttach();
  await _unpairedSurrogateRejected();
  await _recentHistoryPreserved();
  print('lyrics project tests passed');
}

void _check(bool condition, String label) {
  if (!condition) throw StateError('check failed: $label');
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

Map<String, Object?> _lyricsValue(String status, String receivedBytes) {
  return <String, Object?>{
    'lyrics_status': status,
    'received_bytes': receivedBytes,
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

/// A responder that tracks cumulative UTF-8 bytes from the commands it sees
/// and answers `pending` on non-final chunks, [finalStatus] on the final one.
Future<List<String>> Function(Map<String, Object?> command) _trackedResponder(
  String session,
  String finalStatus,
) {
  var cumulative = 0;
  return (command) async {
    final id = command['id'] as String;
    final args = (command['args'] as Map).cast<String, Object?>();
    final start = int.parse(args['start'] as String);
    final chunk = args['text'] as String;
    final isFinal = args['final'] as bool;
    cumulative = start + utf8.encode(chunk).length;
    return [
      _result(
        id,
        session,
        'applied',
        change: null,
        value: _lyricsValue(isFinal ? finalStatus : 'pending', '$cumulative'),
      ),
    ];
  };
}

/// Global indices of the `lyrics.project` commands inside [transport].
List<int> _lyricsIndices(FakeTransport transport) {
  final indices = <int>[];
  for (var i = 0; i < transport.sent.length; i++) {
    if (transport.sent[i]['op'] == 'lyrics.project') indices.add(i);
  }
  return indices;
}

Map<String, Object?> _argsAt(FakeTransport transport, int index) {
  return (transport.sent[index]['args'] as Map).cast<String, Object?>();
}

bool _isWellFormed(String text) {
  for (var index = 0; index < text.length; index++) {
    final unit = text.codeUnitAt(index);
    if (unit >= 0xd800 && unit <= 0xdbff) {
      if (index + 1 >= text.length) return false;
      final low = text.codeUnitAt(index + 1);
      if (low < 0xdc00 || low > 0xdfff) return false;
      index++;
    } else if (unit >= 0xdc00 && unit <= 0xdfff) {
      return false;
    }
  }
  return true;
}

Future<void> _singleChunkSynced() async {
  final transport = _scriptedHost(_trackedResponder('6', 'synced'));
  final client = await _connected(transport);
  final accepted = await client.projectLyrics(
    LoadRef('6', '12'),
    '[00:01.00] Hello',
    synced: true,
  );
  _check(accepted, 'synced final accepted');
  final indices = _lyricsIndices(transport);
  _check(indices.length == 1, 'one lyrics.project command');
  final command = transport.sent[indices.single];
  final envelopeKeys = command.keys.toSet();
  _check(
    envelopeKeys.length == 7 &&
        envelopeKeys.containsAll(<String>{
          'v',
          'kind',
          'id',
          'session',
          'client',
          'op',
          'args',
        }),
    'command envelope keys',
  );
  _check(
    _sameJson(command['client'], <String, Object?>{
      'session': '6',
      'generation': '1',
    }),
    'client envelope',
  );
  final args = _argsAt(transport, indices.single);
  _check(args.length == 5, 'args carry exactly five fields');
  _check(
    _sameJson(args['load'], <String, Object?>{
      'session': '6',
      'serial': '12',
    }),
    'load args',
  );
  _check(args['text'] == '[00:01.00] Hello', 'text arg');
  _check(args['format'] == 'synced', 'format arg');
  _check(args['start'] == '0', 'start arg');
  _check(args['final'] == true, 'final arg');
  _check(
    utf8.encode(transport.rawSent[indices.single]).length <= 4096,
    'command within 4096 bytes',
  );
  client.detach();
}

Future<void> _singleChunkPlain() async {
  final transport = _scriptedHost(_trackedResponder('6', 'plain'));
  final client = await _connected(transport);
  final accepted = await client.projectLyrics(
    LoadRef('6', '12'),
    'plain words',
    synced: false,
  );
  _check(accepted, 'plain final accepted');
  final args = _argsAt(transport, _lyricsIndices(transport).single);
  _check(args['format'] == 'plain', 'plain format arg');
  client.detach();
}

Future<void> _finalUnavailableReturnsFalse() async {
  final transport = _scriptedHost(_trackedResponder('6', 'unavailable'));
  final client = await _connected(transport);
  final accepted = await client.projectLyrics(
    LoadRef('6', '12'),
    '[00:01.00] Hello',
    synced: true,
  );
  _check(!accepted, 'unavailable final returns false');
  client.detach();
}

Future<void> _emptyTextSendsOneFinalChunk() async {
  final transport = _scriptedHost(_trackedResponder('6', 'plain'));
  final client = await _connected(transport);
  final accepted = await client.projectLyrics(
    LoadRef('6', '12'),
    '',
    synced: false,
  );
  _check(accepted, 'empty text accepted');
  final indices = _lyricsIndices(transport);
  _check(indices.length == 1, 'empty text sends one command');
  final args = _argsAt(transport, indices.single);
  _check(args['text'] == '', 'empty text arg');
  _check(args['start'] == '0', 'empty start arg');
  _check(args['final'] == true, 'empty text is final');
  client.detach();
}

Future<void> _multiChunkAscii() async {
  const total = 20000;
  final text = 'a' * total;
  final transport = _scriptedHost(_trackedResponder('6', 'synced'));
  final client = await _connected(transport);
  final accepted = await client.projectLyrics(
    LoadRef('6', '12'),
    text,
    synced: true,
  );
  _check(accepted, 'multi-chunk accepted');
  final indices = _lyricsIndices(transport);
  _check(indices.length > 1, 'text split into several chunks');
  var offset = 0;
  final rebuilt = StringBuffer();
  BigInt? previousId;
  for (var position = 0; position < indices.length; position++) {
    final index = indices[position];
    final args = _argsAt(transport, index);
    final chunk = args['text'] as String;
    _check(args['start'] == '$offset', 'chunk $position start offset');
    _check(args['format'] == 'synced', 'chunk $position format');
    _check(
      args['final'] == (position == indices.length - 1),
      'chunk $position final flag',
    );
    _check(
      utf8.encode(transport.rawSent[index]).length <= 4096,
      'chunk $position command within 4096 bytes',
    );
    final id = BigInt.parse(transport.sent[index]['id'] as String);
    if (previousId != null) {
      _check(id > previousId, 'chunk $position request id increases');
    }
    previousId = id;
    offset += utf8.encode(chunk).length;
    rebuilt.write(chunk);
  }
  _check(rebuilt.toString() == text, 'chunks reassemble the original text');
  _check(offset == total, 'cumulative UTF-8 bytes match the text');
  client.detach();
}

Future<void> _escapedSizeChunking() async {
  final transport = _scriptedHost(_trackedResponder('6', 'synced'));
  final client = await _connected(transport);
  // 3000 quotes: 3000 raw UTF-8 bytes but 6000 escaped bytes, so the text
  // must split even though the raw text would fit in one command.
  final quotes = '"' * 3000;
  _check(
    await client.projectLyrics(LoadRef('6', '12'), quotes, synced: true),
    'quote-heavy text accepted',
  );
  var indices = _lyricsIndices(transport);
  _check(indices.length >= 2, 'escaped size forces several chunks');
  var rebuilt = StringBuffer();
  for (final index in indices) {
    _check(
      utf8.encode(transport.rawSent[index]).length <= 4096,
      'quote chunk within 4096 bytes',
    );
    rebuilt.write(_argsAt(transport, index)['text'] as String);
  }
  _check(rebuilt.toString() == quotes, 'quote chunks reassemble');

  // 1000 control characters: 1000 raw bytes but 6000 escaped bytes.
  final before = indices.length;
  final controls = '\u0001' * 1000;
  _check(
    await client.projectLyrics(LoadRef('6', '12'), controls, synced: true),
    'control-heavy text accepted',
  );
  indices = _lyricsIndices(transport);
  _check(indices.length - before >= 2, 'control escapes force several chunks');
  rebuilt = StringBuffer();
  for (final index in indices.skip(before)) {
    _check(
      utf8.encode(transport.rawSent[index]).length <= 4096,
      'control chunk within 4096 bytes',
    );
    rebuilt.write(_argsAt(transport, index)['text'] as String);
  }
  _check(rebuilt.toString() == controls, 'control chunks reassemble');
  client.detach();
}

Future<void> _unicodeBoundaries() async {
  final buffer = StringBuffer();
  for (var i = 0; i < 3000; i++) {
    buffer.write('\u{1F600}');
    buffer.write('é');
    buffer.write('世');
  }
  final text = buffer.toString();
  final transport = _scriptedHost(_trackedResponder('6', 'plain'));
  final client = await _connected(transport);
  _check(
    await client.projectLyrics(LoadRef('6', '12'), text, synced: false),
    'unicode text accepted',
  );
  final indices = _lyricsIndices(transport);
  _check(indices.length > 1, 'unicode text split into several chunks');
  // Every UTF-8 byte offset that lands on a code point boundary.
  final boundaryOffsets = <int>{0};
  var bytes = 0;
  var index = 0;
  while (index < text.length) {
    final unit = text.codeUnitAt(index);
    var width = 1;
    if (unit >= 0xd800 && unit <= 0xdbff) width = 2;
    bytes += utf8.encode(text.substring(index, index + width)).length;
    index += width;
    boundaryOffsets.add(bytes);
  }
  var offset = 0;
  final rebuilt = StringBuffer();
  for (var position = 0; position < indices.length; position++) {
    final args = _argsAt(transport, indices[position]);
    final chunk = args['text'] as String;
    final start = int.parse(args['start'] as String);
    _check(start == offset, 'chunk $position start offset');
    _check(
      boundaryOffsets.contains(start),
      'chunk $position start lands on a code point boundary',
    );
    _check(_isWellFormed(chunk), 'chunk $position is well-formed UTF-16');
    _check(
      utf8.encode(transport.rawSent[indices[position]]).length <= 4096,
      'chunk $position command within 4096 bytes',
    );
    offset += utf8.encode(chunk).length;
    rebuilt.write(chunk);
  }
  _check(rebuilt.toString() == text, 'unicode chunks reassemble exactly');
  client.detach();
}

Future<void> _maximalEnvelopeFits() async {
  const wide = '18446744073709551615';
  final transport = _scriptedHost(
    _trackedResponder(wide, 'synced'),
    session: wide,
    generation: wide,
  );
  final client = BridgeClient(transport.exchange);
  await client.connect(wide);
  await client.attach();
  final accepted = await client.projectLyrics(
    LoadRef(wide, wide),
    'b' * 20000,
    synced: true,
  );
  _check(accepted, 'maximal envelope projection accepted');
  final indices = _lyricsIndices(transport);
  _check(indices.length > 1, 'maximal envelope text chunked');
  for (final index in indices) {
    final raw = utf8.encode(transport.rawSent[index]).length;
    _check(raw <= 4096, 'command within 4096 bytes');
    // Session, generation, load and format already match the maximal
    // template; widen the remaining sub-maximal fields (request id, start)
    // and the shorter `final: true` to their maximal widths.
    final command = transport.sent[index];
    final idWidth = (command['id'] as String).length;
    final args = _argsAt(transport, index);
    final startWidth = (args['start'] as String).length;
    final finalWidth = args['final'] == true ? 4 : 5;
    final maximal = raw + (20 - idWidth) + (20 - startWidth) + (5 - finalWidth);
    _check(
      maximal <= 4096,
      'command fits 4096 under a maximal envelope ($maximal bytes)',
    );
  }
  client.detach();
}

Future<void> _capEnforced() async {
  final transport = _scriptedHost(_trackedResponder('6', 'plain'));
  final client = await _connected(transport);
  final load = LoadRef('6', '12');
  _check(
    await client.projectLyrics(load, 'c' * 262144, synced: false),
    'text at the 256 KiB cap accepted',
  );
  var indices = _lyricsIndices(transport);
  _check(indices.length > 1, 'cap-sized text chunked');
  var threw = false;
  try {
    await client.projectLyrics(load, 'c' * 262145, synced: false);
  } on ArgumentError {
    threw = true;
  }
  _check(threw, 'over-cap text refused');
  _check(
    _lyricsIndices(transport).length == indices.length,
    'no command sent for over-cap text',
  );
  final emojiAtCap = '\u{1F600}' * 65536;
  _check(utf8.encode(emojiAtCap).length == 262144, 'emoji cap math');
  _check(
    await client.projectLyrics(load, emojiAtCap, synced: false),
    'emoji text at the cap accepted',
  );
  threw = false;
  try {
    await client.projectLyrics(load, '\u{1F600}' * 65537, synced: false);
  } on ArgumentError {
    threw = true;
  }
  _check(threw, 'over-cap emoji text refused');
  client.detach();
}

Future<void> _overlapRejected() async {
  final gate = Completer<List<String>>();
  var heldCommand = <String, Object?>{};
  var holdLyrics = true;
  final transport = _scriptedHost((command) async {
    if (holdLyrics) {
      heldCommand = command;
      return gate.future;
    }
    final id = command['id'] as String;
    final args = (command['args'] as Map).cast<String, Object?>();
    final received =
        int.parse(args['start'] as String) +
        utf8.encode(args['text'] as String).length;
    return [
      _result(
        id,
        '6',
        'applied',
        change: null,
        value: _lyricsValue('plain', '$received'),
      ),
    ];
  });
  final client = await _connected(transport);
  final load = LoadRef('6', '12');
  final first = client.projectLyrics(load, 'first', synced: false);
  var rejected = false;
  try {
    await client.projectLyrics(load, 'second', synced: false);
  } on StateError {
    rejected = true;
  }
  _check(rejected, 'overlapping call rejected');
  holdLyrics = false;
  final id = heldCommand['id'] as String;
  final args = (heldCommand['args'] as Map).cast<String, Object?>();
  final received =
      int.parse(args['start'] as String) +
      utf8.encode(args['text'] as String).length;
  gate.complete([
    _result(
      id,
      '6',
      'applied',
      change: null,
      value: _lyricsValue('plain', '$received'),
    ),
  ]);
  _check(await first, 'first call completes after release');
  _check(
    await client.projectLyrics(load, 'third', synced: false),
    'call after completion succeeds',
  );
  client.detach();
}

Future<void> _errorPropagation() async {
  var mode = 'transport';
  final transport = _scriptedHost((command) async {
    final id = command['id'] as String;
    switch (mode) {
      case 'transport':
        throw StateError('boom');
      case 'refused':
        return [_result(id, '6', 'refused', refusal: 'stale_load')];
      case 'failed':
        return [_result(id, '6', 'failed', error: 'not_running')];
      case 'error':
        return [_errorLine('6', 'unknown_op', id: id)];
      default:
        final args = (command['args'] as Map).cast<String, Object?>();
        final received =
            int.parse(args['start'] as String) +
            utf8.encode(args['text'] as String).length;
        return [
          _result(
            id,
            '6',
            'applied',
            change: null,
            value: _lyricsValue('synced', '$received'),
          ),
        ];
    }
  });
  final client = await _connected(transport);
  final load = LoadRef('6', '12');

  var caught = Object();
  try {
    await client.projectLyrics(load, 'x', synced: true);
  } catch (error) {
    caught = error;
  }
  _check(caught is BridgeTransportException, 'transport error propagates');

  mode = 'refused';
  caught = Object();
  try {
    await client.projectLyrics(load, 'x', synced: true);
  } catch (error) {
    caught = error;
  }
  _check(caught is BridgeRefusedException, 'refusal propagates');
  _check(
    (caught as BridgeRefusedException).refusal == 'stale_load',
    'refusal code preserved',
  );

  mode = 'failed';
  caught = Object();
  try {
    await client.projectLyrics(load, 'x', synced: true);
  } catch (error) {
    caught = error;
  }
  _check(caught is BridgeFailedException, 'failure propagates');

  mode = 'error';
  caught = Object();
  try {
    await client.projectLyrics(load, 'x', synced: true);
  } catch (error) {
    caught = error;
  }
  _check(caught is BridgeErrorException, 'protocol error propagates');

  // Every failure released the in-flight flag: a good call still succeeds.
  mode = 'good';
  _check(
    await client.projectLyrics(load, 'x', synced: true),
    'call after errors succeeds',
  );
  client.detach();
}

Future<void> _protocolViolations() async {
  late Future<List<String>> Function(Map<String, Object?> command) responder;
  final transport = _scriptedHost((command) => responder(command));
  final client = await _connected(transport);
  final load = LoadRef('6', '12');
  final multi = 'a' * 20000;

  Map<String, Object?> argsOf(Map<String, Object?> command) =>
      (command['args'] as Map).cast<String, Object?>();

  int receivedOf(Map<String, Object?> command) =>
      int.parse(argsOf(command)['start'] as String) +
      utf8.encode(argsOf(command)['text'] as String).length;

  Future<void> expectProtocol(
    Future<List<String>> Function(Map<String, Object?> command) script,
    String label,
  ) async {
    responder = script;
    var caught = Object();
    try {
      await client.projectLyrics(load, multi, synced: true);
    } catch (error) {
      caught = error;
    }
    _check(caught is BridgeProtocolException, label);
  }

  // A non-final chunk must answer pending, nothing else.
  await expectProtocol((command) async {
    return [
      _result(
        command['id'] as String,
        '6',
        'applied',
        change: null,
        value: _lyricsValue('synced', '${receivedOf(command)}'),
      ),
    ];
  }, 'non-final synced status refused');

  await expectProtocol((command) async {
    return [
      _result(
        command['id'] as String,
        '6',
        'applied',
        change: null,
        value: _lyricsValue('unavailable', '${receivedOf(command)}'),
      ),
    ];
  }, 'non-final unavailable status refused');

  // A final chunk must answer the format or unavailable, never pending.
  responder = (command) async {
    return [
      _result(
        command['id'] as String,
        '6',
        'applied',
        change: null,
        value: _lyricsValue('pending', '${receivedOf(command)}'),
      ),
    ];
  };
  var caught = Object();
  try {
    await client.projectLyrics(load, 'x', synced: true);
  } catch (error) {
    caught = error;
  }
  _check(caught is BridgeProtocolException, 'final pending status refused');

  // A final chunk answering the wrong format is refused.
  responder = (command) async {
    return [
      _result(
        command['id'] as String,
        '6',
        'applied',
        change: null,
        value: _lyricsValue('plain', '${receivedOf(command)}'),
      ),
    ];
  };
  caught = Object();
  try {
    await client.projectLyrics(load, 'x', synced: true);
  } catch (error) {
    caught = error;
  }
  _check(caught is BridgeProtocolException, 'final wrong format refused');

  // received_bytes must equal the expected cumulative UTF-8 bytes.
  await expectProtocol((command) async {
    return [
      _result(
        command['id'] as String,
        '6',
        'applied',
        change: null,
        value: _lyricsValue('pending', '${receivedOf(command) + 1}'),
      ),
    ];
  }, 'received_bytes mismatch refused');

  // The reply must carry change: null.
  await expectProtocol((command) async {
    return [
      _result(
        command['id'] as String,
        '6',
        'applied',
        change: <String, Object?>{
          'kind': 'favorite',
          'item': <String, Object?>{'kind': 'track', 'id': '42'},
        },
        value: _lyricsValue('pending', '${receivedOf(command)}'),
      ),
    ];
  }, 'non-null change refused');

  // No events may arrive with the reply.
  await expectProtocol((command) async {
    return [
      _result(
        command['id'] as String,
        '6',
        'applied',
        change: null,
        value: _lyricsValue('pending', '${receivedOf(command)}'),
      ),
      _eventLine('6', '1', <String, Object?>{
        'kind': 'favorite',
        'item': <String, Object?>{'kind': 'track', 'id': '42'},
      }),
    ];
  }, 'events with the reply refused');

  // The reply must carry a value.
  await expectProtocol((command) async {
    return [_result(command['id'] as String, '6', 'applied', change: null)];
  }, 'missing value refused');

  // Malformed value shapes are refused by the wire decoder.
  for (final entry in <String, Object?>{
    'bogus status': _lyricsValue('bogus', '5'),
    'extra key': <String, Object?>{
      'lyrics_status': 'pending',
      'received_bytes': '5',
      'extra': 1,
    },
    'integer received_bytes': <String, Object?>{
      'lyrics_status': 'pending',
      'received_bytes': 5,
    },
    'non-canonical received_bytes': _lyricsValue('pending', '05'),
    'missing received_bytes': <String, Object?>{'lyrics_status': 'pending'},
  }.entries) {
    responder = (command) async {
      return [
        _result(
          command['id'] as String,
          '6',
          'applied',
          change: null,
          value: entry.value,
        ),
      ];
    };
    caught = Object();
    try {
      await client.projectLyrics(load, 'x', synced: true);
    } catch (error) {
      caught = error;
    }
    _check(
      caught is BridgeProtocolException,
      'malformed value refused: ${entry.key}',
    );
  }
  client.detach();
}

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

  for (final status in ['pending', 'synced', 'plain', 'unavailable']) {
    final reply = decodeReply(replyWith(_lyricsValue(status, '123')));
    final value = (reply['value'] as Map).cast<String, Object?>();
    _check(value['lyrics_status'] == status, 'wire accepts $status');
    _check(value['received_bytes'] == '123', 'wire keeps received_bytes');
  }

  void expectFormat(Object? value, String label) {
    var threw = false;
    try {
      decodeReply(replyWith(value));
    } on FormatException {
      threw = true;
    }
    _check(threw, 'wire refuses $label');
  }

  expectFormat(_lyricsValue('bogus', '5'), 'unknown lyrics_status');
  expectFormat(_lyricsValue('pending', '05'), 'non-canonical received_bytes');
  expectFormat(
    _lyricsValue('pending', '18446744073709551616'),
    'u64 overflow',
  );
  expectFormat(<String, Object?>{'lyrics_status': 'pending'}, 'missing field');
  expectFormat(<String, Object?>{'received_bytes': '5'}, 'missing status');
  expectFormat(<String, Object?>{
    'lyrics_status': 'pending',
    'received_bytes': '5',
    'extra': 1,
  }, 'extra field');
  expectFormat(<String, Object?>{
    'lyrics_status': 'pending',
    'received_bytes': 5,
  }, 'integer received_bytes');
}

Future<void> _requiresAttach() async {
  final transport = _scriptedHost(
    (command) async => throw StateError('no operation expected'),
  );
  final client = BridgeClient(transport.exchange);
  final load = LoadRef('6', '12');
  var threw = false;
  try {
    await client.projectLyrics(load, 'x', synced: true);
  } on StateError {
    threw = true;
  }
  _check(threw, 'detached client refused');
  await client.connect('6');
  threw = false;
  try {
    await client.projectLyrics(load, 'x', synced: true);
  } on StateError {
    threw = true;
  }
  _check(threw, 'unattached client refused');
  _check(_lyricsIndices(transport).isEmpty, 'no command sent before attach');
  client.detach();
}

Future<void> _unpairedSurrogateRejected() async {
  final transport = _scriptedHost(_trackedResponder('6', 'synced'));
  final client = await _connected(transport);
  final load = LoadRef('6', '12');
  for (final bad in ['\uD800', '\uDC00', 'a\uD800b', 'a\uD800', 'a\uDC00']) {
    var threw = false;
    try {
      await client.projectLyrics(load, bad, synced: true);
    } on ArgumentError {
      threw = true;
    }
    _check(threw, 'unpaired surrogate refused');
  }
  _check(_lyricsIndices(transport).isEmpty, 'no command sent for bad text');
  _check(
    await client.projectLyrics(load, '\u{1F600}', synced: true),
    'valid surrogate pair accepted',
  );
  client.detach();
}

Future<void> _recentHistoryPreserved() async {
  final transport = _scriptedHost((command) async {
    if (command['op'] == 'history.recent') {
      return [
        _result(
          command['id'] as String,
          '6',
          'applied',
          change: null,
          value: <String, Object?>{
            'total': '1',
            'items': [
              <String, Object?>{'kind': 'track', 'id': '42'},
            ],
          },
        ),
      ];
    }
    throw StateError('unexpected op ${command['op']}');
  });
  final client = await _connected(transport);
  final items = await client.recentHistory(limit: 1);
  _check(items.length == 1, 'recentHistory row count');
  _check(
    items.single.kind == 'track' && items.single.id == '42',
    'recentHistory still parses items',
  );
  client.detach();
}
