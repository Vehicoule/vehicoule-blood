import 'dart:convert';

const int _wireVersion = 1;
final BigInt _maxU64 = BigInt.parse('18446744073709551615');

const Set<String> _resultKeys = <String>{
  'v',
  'kind',
  'id',
  'session',
  'status',
  'change',
  'value',
  'refusal',
  'error',
};
const Set<String> _resultRequired = <String>{
  'v',
  'kind',
  'id',
  'session',
  'status',
};
const Set<String> _appliedKeys = <String>{
  'v',
  'kind',
  'id',
  'session',
  'status',
  'change',
  'value',
};
const Set<String> _appliedRequired = <String>{
  'v',
  'kind',
  'id',
  'session',
  'status',
  'change',
};
const Set<String> _refusedKeys = <String>{
  'v',
  'kind',
  'id',
  'session',
  'status',
  'refusal',
};
const Set<String> _refusedRequired = <String>{
  'v',
  'kind',
  'id',
  'session',
  'status',
  'refusal',
};
const Set<String> _failedKeys = <String>{
  'v',
  'kind',
  'id',
  'session',
  'status',
  'error',
};
const Set<String> _failedRequired = <String>{
  'v',
  'kind',
  'id',
  'session',
  'status',
  'error',
};
const Set<String> _errorKeys = <String>{
  'v',
  'kind',
  'id',
  'session',
  'error',
  'detail',
};
const Set<String> _errorRequired = <String>{'v', 'kind', 'session', 'error'};
const Set<String> _eventKeys = <String>{
  'v',
  'kind',
  'session',
  'seq',
  'change',
};
const Set<String> _eventRequired = <String>{
  'v',
  'kind',
  'session',
  'seq',
  'change',
};
const Set<String> _itemKeys = <String>{'kind', 'id'};
const Set<String> _loadKeys = <String>{'session', 'serial'};
const Set<String> _seekKeys = <String>{'load', 'target_ms', 'serial'};
const Set<String> _clientKeys = <String>{'session', 'generation'};
const Set<String> _attachValueKeys = <String>{
  'client',
  'active',
  'playing',
  'favorite',
};
const Set<String> _queueListValueKeys = <String>{
  'entries',
  'selected',
  'active',
};
const Set<String> _queueEntryKeys = <String>{'entry', 'track_id'};
const Set<String> _savedPageValueKeys = <String>{
  'revision',
  'total',
  'has_more',
  'rows',
};
const Set<String> _savedRowKeys = <String>{'item', 'favorite'};
const Set<String> _favoriteChangeKeys = <String>{'kind', 'item'};
const Set<String> _saveChangeKeys = <String>{'kind', 'item'};
const Set<String> _playbackChangeKeys = <String>{'kind', 'playing', 'active'};
const Set<String> _enqueuedChangeKeys = <String>{
  'kind',
  'entry',
  'track_id',
  'queue_len',
};
const Set<String> _removedChangeKeys = <String>{'kind', 'entry', 'queue_len'};
const Set<String> _activeKeys = <String>{'load', 'position_ms'};
const Set<String> _positionChangeKeys = <String>{'kind', 'load'};
const Set<String> _positionEventKeys = <String>{'kind', 'load', 'seek_serial'};
const Set<String> _positionRequired = <String>{'kind', 'load'};
const Set<String> _itemKinds = <String>{'track', 'album', 'video', 'book'};

/// Decodes one v1 host response, retaining canonical u64 wire strings.
///
/// Throws [FormatException] for malformed JSON, unsupported envelopes, unknown
/// fields, invalid nested values, and values outside the unsigned 64-bit range.
Map<String, Object?> decodeReply(String input) {
  final Object? decoded = jsonDecode(input);
  _rejectDuplicateFields(input);
  final envelope = _object(decoded, 'envelope');
  final kind = _string(envelope, 'kind', 'envelope');
  switch (kind) {
    case 'result':
      _result(envelope);
      break;
    case 'error':
      _error(envelope);
      break;
    case 'event':
      _event(envelope);
      break;
    default:
      _invalid('unsupported envelope kind "$kind"');
  }
  return envelope;
}

void _result(Map<String, Object?> envelope) {
  _keys(envelope, _resultKeys, _resultRequired, 'result');
  _common(envelope, 'result');
  _u64(envelope['id'], 'result.id');
  final status = _string(envelope, 'status', 'result');
  switch (status) {
    case 'applied':
      _keys(envelope, _appliedKeys, _appliedRequired, 'result');
      final change = envelope['change'];
      if (change != null) {
        _change(change, 'result.change', allowSeekSerial: false);
      }
      if (envelope.containsKey('value')) {
        _value(envelope['value'], 'result.value');
      }
      break;
    case 'refused':
      _keys(envelope, _refusedKeys, _refusedRequired, 'result');
      _code(envelope['refusal'], 'result.refusal');
      break;
    case 'failed':
      _keys(envelope, _failedKeys, _failedRequired, 'result');
      _code(envelope['error'], 'result.error');
      break;
    default:
      _invalid('unsupported result status "$status"');
  }
}

void _error(Map<String, Object?> envelope) {
  _keys(envelope, _errorKeys, _errorRequired, 'error');
  _common(envelope, 'error');
  if (envelope.containsKey('id')) {
    _u64(envelope['id'], 'error.id');
  }
  _code(envelope['error'], 'error.error');
  // Diagnostic detail is deliberately op-independent JSON in v1.
}

void _event(Map<String, Object?> envelope) {
  _keys(envelope, _eventKeys, _eventRequired, 'event');
  _common(envelope, 'event');
  _u64(envelope['seq'], 'event.seq');
  final change = envelope['change'];
  if (change == null) _invalid('event.change must be an object');
  _change(change, 'event.change', allowSeekSerial: true);
}

void _common(Map<String, Object?> envelope, String path) {
  final version = envelope['v'];
  if (version is! int || version != _wireVersion) {
    _invalid('$path.v must be the integer 1');
  }
  _u64(envelope['session'], '$path.session');
}

void _change(Object? value, String path, {required bool allowSeekSerial}) {
  final change = _object(value, path);
  final kind = _string(change, 'kind', path);
  switch (kind) {
    case 'favorite':
      _keys(change, _favoriteChangeKeys, _favoriteChangeKeys, path);
      _item(change['item'], '$path.item');
      break;
    case 'saved':
    case 'unsaved':
      _keys(change, _saveChangeKeys, _saveChangeKeys, path);
      _item(change['item'], '$path.item');
      break;
    case 'playback':
      _keys(change, _playbackChangeKeys, _playbackChangeKeys, path);
      final playing = change['playing'];
      if (playing != null) _item(playing, '$path.playing');
      final active = change['active'];
      if (active != null) _active(active, '$path.active');
      break;
    case 'enqueued':
      _keys(change, _enqueuedChangeKeys, _enqueuedChangeKeys, path);
      _load(change['entry'], '$path.entry');
      _u64(change['track_id'], '$path.track_id');
      _u64(change['queue_len'], '$path.queue_len');
      break;
    case 'removed':
      _keys(change, _removedChangeKeys, _removedChangeKeys, path);
      _load(change['entry'], '$path.entry');
      _u64(change['queue_len'], '$path.queue_len');
      break;
    case 'position':
      _keys(
        change,
        allowSeekSerial ? _positionEventKeys : _positionChangeKeys,
        _positionRequired,
        path,
      );
      _load(change['load'], '$path.load');
      if (allowSeekSerial && change.containsKey('seek_serial')) {
        _u64(change['seek_serial'], '$path.seek_serial');
      }
      break;
    default:
      _invalid('unsupported change kind "$kind"');
  }
}

void _item(Object? value, String path) {
  final item = _object(value, path);
  _keys(item, _itemKeys, _itemKeys, path);
  final kind = _string(item, 'kind', path);
  if (!_itemKinds.contains(kind)) _invalid('unsupported item kind "$kind"');
  _u64(item['id'], '$path.id');
}

void _load(Object? value, String path) {
  final load = _object(value, path);
  _keys(load, _loadKeys, _loadKeys, path);
  _u64(load['session'], '$path.session');
  _u64(load['serial'], '$path.serial');
}

/// An active playback load with its position, shared by attach snapshots and
/// playback change notifications.
void _active(Object? value, String path) {
  final current = _object(value, path);
  _keys(current, _activeKeys, _activeKeys, path);
  _load(current['load'], '$path.load');
  _u64(current['position_ms'], '$path.position_ms');
}

void _seek(Map<String, Object?> seek, String path) {
  _keys(seek, _seekKeys, _seekKeys, path);
  _load(seek['load'], '$path.load');
  _u64(seek['target_ms'], '$path.target_ms');
  _u64(seek['serial'], '$path.serial');
}

void _value(Object? value, String path) {
  final object = _object(value, path);
  if (object.containsKey('entries') || object.containsKey('selected')) {
    _queueListValue(object, path);
  } else if (object.keys.any(_savedPageValueKeys.contains)) {
    _savedPageValue(object, path);
  } else if (object.keys.any(_attachValueKeys.contains)) {
    _attachValue(object, path);
  } else if (object.keys.any(_seekKeys.contains)) {
    _seek(object, path);
  } else {
    _invalid('$path has an unknown object shape');
  }
}

void _queueListValue(Map<String, Object?> value, String path) {
  _keys(value, _queueListValueKeys, _queueListValueKeys, path);
  final entries = value['entries'];
  if (entries is! List) _invalid('$path.entries must be an array');
  for (var i = 0; i < entries.length; i++) {
    final row = _object(entries[i], '$path.entries[$i]');
    _keys(row, _queueEntryKeys, _queueEntryKeys, '$path.entries[$i]');
    _load(row['entry'], '$path.entries[$i].entry');
    _u64(row['track_id'], '$path.entries[$i].track_id');
  }
  final selected = value['selected'];
  if (selected != null) _load(selected, '$path.selected');
  final active = value['active'];
  if (active != null) _active(active, '$path.active');
}

void _savedPageValue(Map<String, Object?> value, String path) {
  _keys(value, _savedPageValueKeys, _savedPageValueKeys, path);
  _u64(value['revision'], '$path.revision');
  _u64(value['total'], '$path.total');
  if (value['has_more'] is! bool) {
    _invalid('$path.has_more must be a boolean');
  }
  final rows = value['rows'];
  if (rows is! List) _invalid('$path.rows must be an array');
  for (var i = 0; i < rows.length; i++) {
    final row = _object(rows[i], '$path.rows[$i]');
    _keys(row, _savedRowKeys, _savedRowKeys, '$path.rows[$i]');
    _item(row['item'], '$path.rows[$i].item');
    if (row['favorite'] is! bool) {
      _invalid('$path.rows[$i].favorite must be a boolean');
    }
  }
}

void _attachValue(Map<String, Object?> value, String path) {
  _keys(value, _attachValueKeys, _attachValueKeys, path);
  final client = _object(value['client'], '$path.client');
  _keys(client, _clientKeys, _clientKeys, '$path.client');
  _u64(client['session'], '$path.client.session');
  _u64(client['generation'], '$path.client.generation');

  final active = value['active'];
  if (active != null) _active(active, '$path.active');
  final playing = value['playing'];
  if (playing != null) _item(playing, '$path.playing');
  if (value['favorite'] is! bool) {
    _invalid('$path.favorite must be a boolean');
  }
}

Map<String, Object?> _object(Object? value, String path) {
  if (value is! Map) _invalid('$path must be an object');
  final result = <String, Object?>{};
  for (final entry in value.entries) {
    final key = entry.key;
    if (key is! String) _invalid('$path has a non-string key');
    result[key] = entry.value;
  }
  return result;
}

void _keys(
  Map<String, Object?> object,
  Set<String> allowed,
  Set<String> required,
  String path,
) {
  for (final key in object.keys) {
    if (!allowed.contains(key)) _invalid('$path has unknown field "$key"');
  }
  for (final key in required) {
    if (!object.containsKey(key)) _invalid('$path is missing "$key"');
  }
}

String _string(Map<String, Object?> object, String key, String path) {
  final value = object[key];
  if (value is! String) _invalid('$path.$key must be a string');
  return value;
}

void _code(Object? value, String path) {
  if (value is! String || value.isEmpty) {
    _invalid('$path must be a non-empty string');
  }
}

BigInt _u64(Object? value, String path) {
  if (value is! String || value.isEmpty) {
    _invalid('$path must be a canonical decimal string');
  }
  if (value.length > 1 && value.startsWith('0')) {
    _invalid('$path has a leading zero');
  }
  for (final codeUnit in value.codeUnits) {
    if (codeUnit < 48 || codeUnit > 57) {
      _invalid('$path must contain decimal digits only');
    }
  }
  if (value.length > 20) _invalid('$path overflows u64');
  final parsed = BigInt.tryParse(value);
  if (parsed == null || parsed > _maxU64) _invalid('$path overflows u64');
  return parsed;
}

void _rejectDuplicateFields(String input) {
  _DuplicateFieldChecker(input).check();
}

class _DuplicateFieldChecker {
  _DuplicateFieldChecker(this.input);

  final String input;
  var index = 0;

  void check() {
    _value();
  }

  void _whitespace() {
    while (index < input.length) {
      final unit = input.codeUnitAt(index);
      if (unit != 32 && unit != 9 && unit != 10 && unit != 13) return;
      index++;
    }
  }

  String _string() {
    final start = index;
    index++;
    while (index < input.length) {
      final unit = input.codeUnitAt(index++);
      if (unit == 34) {
        return jsonDecode(input.substring(start, index)) as String;
      }
      if (unit == 92) index++;
    }
    _invalid('unterminated JSON string');
  }

  void _value() {
    _whitespace();
    if (index >= input.length) _invalid('missing JSON value');
    final unit = input.codeUnitAt(index);
    if (unit == 123) {
      _object();
      return;
    }
    if (unit == 91) {
      _array();
      return;
    }
    if (unit == 34) {
      _string();
      return;
    }
    while (index < input.length) {
      final unit = input.codeUnitAt(index);
      if (unit == 44 ||
          unit == 93 ||
          unit == 125 ||
          unit == 32 ||
          unit == 9 ||
          unit == 10 ||
          unit == 13) {
        return;
      }
      index++;
    }
  }

  void _object() {
    index++;
    final keys = <String>{};
    _whitespace();
    if (input.codeUnitAt(index) == 125) {
      index++;
      return;
    }
    while (true) {
      _whitespace();
      final key = _string();
      if (!keys.add(key)) _invalid('duplicate field "$key"');
      _whitespace();
      index++;
      _value();
      _whitespace();
      final delimiter = input.codeUnitAt(index++);
      if (delimiter == 125) return;
    }
  }

  void _array() {
    index++;
    _whitespace();
    if (input.codeUnitAt(index) == 93) {
      index++;
      return;
    }
    while (true) {
      _value();
      _whitespace();
      final delimiter = input.codeUnitAt(index++);
      if (delimiter == 93) return;
    }
  }
}

Never _invalid(String message) {
  throw FormatException(message);
}
