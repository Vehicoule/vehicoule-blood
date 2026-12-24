import 'wire.dart';

void main() {
  _validExamples();
  _invalidEnvelopes();
  _invalidNestedValues();
  _invalidU64();
  print('wire decoder tests passed');
}

void _validExamples() {
  final favorite = decodeReply(
    '{"v":1,"kind":"result","id":"7","session":"6","status":"applied","change":{"kind":"favorite","item":{"kind":"track","id":"42"}}}',
  );
  _check(favorite['v'] == 1, 'v stays an integer');
  _check(favorite['id'] == '7', 'request id stays a string');
  final favoriteChange = _object(favorite['change']);
  final favoriteItem = _object(favoriteChange['item']);
  _check(favoriteItem['kind'] == 'track', 'favorite item kind');
  _check(favoriteItem['id'] == '42', 'favorite item id');

  final hello = decodeReply(
    '{"v":1,"kind":"result","id":"1","session":"6","status":"applied","change":null}',
  );
  _check(hello['change'] == null, 'hello applied no-op');

  final attach = decodeReply(
    '{"v":1,"kind":"result","id":"2","session":"6","status":"applied","change":null,"value":{"client":{"session":"6","generation":"3"},"active":null,"playing":null,"favorite":false}}',
  );
  final attachValue = _object(attach['value']);
  final client = _object(attachValue['client']);
  _check(client['session'] == '6', 'attach client session');
  _check(client['generation'] == '3', 'attach client generation');
  _check(attachValue['active'] == null, 'attach active null');
  _check(attachValue['playing'] == null, 'attach playing null');
  _check(attachValue['favorite'] == false, 'attach favorite false');

  final refused = decodeReply(
    '{"v":1,"kind":"result","id":"7","session":"6","status":"refused","refusal":"stale_client"}',
  );
  _check(refused['refusal'] == 'stale_client', 'typed refusal');

  final failed = decodeReply(
    '{"v":1,"kind":"result","id":"7","session":"6","status":"failed","error":"not_running"}',
  );
  _check(failed['error'] == 'not_running', 'failed result');

  final error = decodeReply(
    '{"v":1,"kind":"error","id":"9","session":"6","error":"unknown_field","detail":{"field":"valu"}}',
  );
  _check(error['error'] == 'unknown_field', 'protocol error');
  _check(_object(error['detail'])['field'] == 'valu', 'error detail');
  final errorWithoutId = decodeReply(
    '{"v":1,"kind":"error","session":"6","error":"not_ready"}',
  );
  _check(!errorWithoutId.containsKey('id'), 'error id is optional');

  final seek = decodeReply(
    '{"v":1,"kind":"result","id":"8","session":"6","status":"applied","change":null,"value":{"load":{"session":"6","serial":"12"},"target_ms":"90000","serial":"5"}}',
  );
  final seekValue = _object(seek['value']);
  _check(_object(seekValue['load'])['serial'] == '12', 'seek load');
  _check(seekValue['target_ms'] == '90000', 'seek target');
  _check(seekValue['serial'] == '5', 'seek serial');

  final position = decodeReply(
    '{"v":1,"kind":"result","id":"9","session":"6","status":"applied","change":{"kind":"position","load":{"session":"6","serial":"12"}}}',
  );
  _check(
    _object(_object(position['change'])['load'])['serial'] == '12',
    'position result',
  );

  final event = decodeReply(
    '{"v":1,"kind":"event","session":"6","seq":"12","change":{"kind":"position","load":{"session":"6","serial":"12"},"seek_serial":"5"}}',
  );
  _check(event['seq'] == '12', 'event sequence');
  final eventChange = _object(event['change']);
  _check(eventChange['seek_serial'] == '5', 'event seek serial');

  final saved = decodeReply(
    '{"v":1,"kind":"result","id":"17","session":"6","status":"applied","change":{"kind":"saved","item":{"kind":"track","id":"42"}}}',
  );
  _check(_object(saved['change'])['kind'] == 'saved', 'saved change kind');
  _check(
    _object(_object(saved['change'])['item'])['id'] == '42',
    'saved change item',
  );

  final unsavedEvent = decodeReply(
    '{"v":1,"kind":"event","session":"6","seq":"8","change":{"kind":"unsaved","item":{"kind":"track","id":"42"}}}',
  );
  _check(
    _object(unsavedEvent['change'])['kind'] == 'unsaved',
    'unsaved event kind',
  );

  final playback = decodeReply(
    '{"v":1,"kind":"result","id":"20","session":"6","status":"applied","change":{"kind":"playback","playing":{"kind":"track","id":"42"},"active":{"load":{"session":"6","serial":"13"},"position_ms":"95000"}}}',
  );
  final playbackChange = _object(playback['change']);
  _check(playbackChange['kind'] == 'playback', 'playback change kind');
  _check(
    _object(playbackChange['playing'])['id'] == '42',
    'playback playing item',
  );
  final playbackActive = _object(playbackChange['active']);
  _check(
    _object(playbackActive['load'])['serial'] == '13',
    'playback active load',
  );
  _check(playbackActive['position_ms'] == '95000', 'playback active position');

  final playbackPaused = decodeReply(
    '{"v":1,"kind":"result","id":"19","session":"6","status":"applied","change":{"kind":"playback","playing":null,"active":null}}',
  );
  final pausedChange = _object(playbackPaused['change']);
  _check(pausedChange['playing'] == null, 'playback pause null playing');
  _check(pausedChange['active'] == null, 'playback pause null active');

  final queueListEmpty = decodeReply(
    '{"v":1,"kind":"result","id":"27","session":"6","status":"applied","change":null,"value":{"entries":[],"selected":null,"active":null}}',
  );
  final emptyQueueVal = _object(queueListEmpty['value']);
  _check((emptyQueueVal['entries'] as List).isEmpty, 'empty queue entries');
  _check(emptyQueueVal['selected'] == null, 'empty queue selected null');
  _check(emptyQueueVal['active'] == null, 'empty queue active null');

  final queueList = decodeReply(
    '{"v":1,"kind":"result","id":"28","session":"6","status":"applied","change":null,"value":{"entries":[{"entry":{"session":"6","serial":"1"},"track_id":"42"},{"entry":{"session":"6","serial":"2"},"track_id":"43"}],"selected":{"session":"6","serial":"1"},"active":{"load":{"session":"6","serial":"14"},"position_ms":"95000"}}}',
  );
  final queueVal = _object(queueList['value']);
  final entries = queueVal['entries'] as List;
  _check(entries.length == 2, 'queue entries length');
  _check(_object(entries[0])['track_id'] == '42', 'queue entry 0 track_id');
  _check(
    _object(queueVal['selected'])['serial'] == '1',
    'queue selected serial',
  );
  _check(
    _object(queueVal['active'])['position_ms'] == '95000',
    'queue active position',
  );

  final enqueued = decodeReply(
    '{"v":1,"kind":"result","id":"29","session":"6","status":"applied","change":{"kind":"enqueued","entry":{"session":"6","serial":"3"},"track_id":"42","queue_len":"3"}}',
  );
  final enqueuedChange = _object(enqueued['change']);
  _check(enqueuedChange['kind'] == 'enqueued', 'enqueued change kind');
  _check(enqueuedChange['track_id'] == '42', 'enqueued track_id');
  _check(enqueuedChange['queue_len'] == '3', 'enqueued queue_len');

  final enqueuedEvent = decodeReply(
    '{"v":1,"kind":"event","session":"6","seq":"10","change":{"kind":"enqueued","entry":{"session":"6","serial":"3"},"track_id":"42","queue_len":"3"}}',
  );
  _check(
    _object(enqueuedEvent['change'])['kind'] == 'enqueued',
    'enqueued event kind',
  );

  final removed = decodeReply(
    '{"v":1,"kind":"result","id":"30","session":"6","status":"applied","change":{"kind":"removed","entry":{"session":"6","serial":"3"},"queue_len":"2"}}',
  );
  final removedChange = _object(removed['change']);
  _check(removedChange['kind'] == 'removed', 'removed change kind');
  _check(removedChange['queue_len'] == '2', 'removed queue_len');

  final removedEvent = decodeReply(
    '{"v":1,"kind":"event","session":"6","seq":"11","change":{"kind":"removed","entry":{"session":"6","serial":"3"},"queue_len":"2"}}',
  );
  _check(
    _object(removedEvent['change'])['kind'] == 'removed',
    'removed event kind',
  );

  final savedPage = decodeReply(
    '{"v":1,"kind":"result","id":"31","session":"6","status":"applied","change":null,"value":{"revision":"4","total":"2","has_more":true,"rows":[{"item":{"kind":"track","id":"42"},"favorite":true}]}}',
  );
  final savedPageVal = _object(savedPage['value']);
  _check(savedPageVal['revision'] == '4', 'saved page revision');
  _check(savedPageVal['total'] == '2', 'saved page total');
  _check(savedPageVal['has_more'] == true, 'saved page has_more');
  final savedRows = savedPageVal['rows'] as List;
  _check(savedRows.length == 1, 'saved page rows length');
  _check(_object(savedRows[0])['favorite'] == true, 'saved page row favorite');

  const max = '18446744073709551615';
  final maximum = decodeReply(
    '{"v":1,"kind":"event","session":"$max","seq":"$max","change":{"kind":"position","load":{"session":"$max","serial":"$max"},"seek_serial":"$max"}}',
  );
  _check(maximum['session'] == max, 'maximum session u64');
  _check(maximum['seq'] == max, 'maximum seq u64');
  _check(
    _object(_object(maximum['change'])['load'])['serial'] == max,
    'maximum nested u64',
  );
}

void _invalidEnvelopes() {
  _rejects('{', 'malformed JSON');
  _rejects(
    '{"v":1,"v":1,"kind":"result","id":"7","session":"6","status":"applied","change":null}',
    'duplicate envelope field',
  );
  _rejects(
    r'{"v":1,"kind":"result","id":"7","\u0069d":"8","session":"6","status":"applied","change":null}',
    'escaped duplicate envelope field',
  );
  _rejects('[]', 'non-object envelope');
  _rejects('null', 'null envelope');
  _rejects(
    '{"v":1,"kind":"command","id":"7","session":"6","op":"hello","args":{}}',
    'command is not a response',
  );
  _rejects(
    '{"v":1,"kind":"result","id":"7","session":"6","status":"applied","change":null,"extra":0}',
    'unknown result field',
  );
  _rejects(
    '{"v":1,"kind":"result","id":"7","session":"6","status":"applied"}',
    'applied result requires change',
  );
  _rejects(
    '{"v":1,"kind":"result","id":"7","session":"6","status":"refused","refusal":"stale_client","change":null}',
    'refused result rejects change',
  );
  _rejects(
    '{"v":1,"kind":"result","id":"7","session":"6","status":"failed","error":"not_running","value":null}',
    'failed result rejects value',
  );
  _rejects(
    '{"v":1,"kind":"result","id":"7","session":"6","status":"applied","change":null,"refusal":"stale_client"}',
    'applied result rejects refusal',
  );
  _rejects(
    '{"v":1,"kind":"result","id":"7","session":"6","status":"unknown","change":null}',
    'unknown result status',
  );
  _rejects(
    '{"v":1,"kind":"result","session":"6","status":"applied","change":null}',
    'result id is required',
  );
  _rejects(
    '{"v":1,"kind":"result","id":7,"session":"6","status":"applied","change":null}',
    'numeric result id',
  );
  _rejects(
    '{"v":1,"kind":"result","id":"7","session":6,"status":"applied","change":null}',
    'numeric session',
  );
  _rejects(
    '{"v":1,"kind":"error","id":"9","session":"6","error":"unknown_field","extra":null}',
    'unknown error field',
  );
  _rejects(
    '{"v":1,"kind":"error","id":"9","session":"6"}',
    'error code is required',
  );
  _rejects(
    '{"v":1,"kind":"error","id":null,"session":"6","error":"not_ready"}',
    'null error id',
  );
  _rejects(
    '{"v":1,"kind":"error","session":"6","error":""}',
    'empty error code',
  );
  _rejects(
    '{"v":1,"kind":"event","session":"6","seq":"12","change":{"kind":"position","load":{"session":"6","serial":"12"}},"id":"9"}',
    'event rejects id',
  );
  _rejects(
    '{"v":1,"kind":"event","session":"6","change":{"kind":"position","load":{"session":"6","serial":"12"}}}',
    'event seq is required',
  );
  _rejects(
    '{"v":1,"kind":"event","session":"6","seq":12,"change":{"kind":"position","load":{"session":"6","serial":"12"}}}',
    'numeric event seq',
  );
  _rejects(
    '{"v":1,"kind":"event","session":"6","seq":"12","change":null}',
    'event change cannot be null',
  );

  for (final version in ['"1"', '1.0', '1e0', 'true', '2', 'null']) {
    _rejects(
      '{"v":$version,"kind":"result","id":"7","session":"6","status":"applied","change":null}',
      'invalid version $version',
    );
  }
}

void _invalidNestedValues() {
  _rejects(
    '{"v":1,"kind":"result","id":"7","session":"6","status":"applied","change":{"kind":"favorite","item":{"kind":"track","id":"42"},"extra":0}}',
    'unknown change field',
  );
  _rejects(
    '{"v":1,"kind":"result","id":"7","session":"6","status":"applied","change":{"kind":"favorite","item":{"kind":"track","kind":"album","id":"42"}}}',
    'duplicate item field',
  );
  _rejects(
    '{"v":1,"kind":"result","id":"2","session":"6","status":"applied","change":null,"value":{"client":{"session":"6","generation":"3","generation":"4"},"active":null,"playing":null,"favorite":false}}',
    'duplicate client field',
  );
  _rejects(
    '{"v":1,"kind":"error","session":"6","error":"unknown_field","detail":{"field":"valu","field":"other"}}',
    'duplicate detail field',
  );
  _rejects(
    '{"v":1,"kind":"result","id":"7","session":"6","status":"applied","change":{"kind":"mystery"}}',
    'unknown change kind',
  );
  _rejects(
    '{"v":1,"kind":"result","id":"7","session":"6","status":"applied","change":{"kind":"saved","item":{"kind":"track","id":"42"},"extra":0}}',
    'unknown save change field',
  );
  _rejects(
    '{"v":1,"kind":"result","id":"7","session":"6","status":"applied","change":{"kind":"saved"}}',
    'save change requires item',
  );
  _rejects(
    '{"v":1,"kind":"result","id":"7","session":"6","status":"applied","change":{"kind":"playback","playing":null}}',
    'playback change requires active',
  );
  _rejects(
    '{"v":1,"kind":"result","id":"7","session":"6","status":"applied","change":{"kind":"playback","playing":null,"active":null,"extra":0}}',
    'unknown playback change field',
  );
  _rejects(
    '{"v":1,"kind":"result","id":"7","session":"6","status":"applied","change":{"kind":"playback","playing":{"kind":"track"},"active":null}}',
    'playback playing item id required',
  );
  _rejects(
    '{"v":1,"kind":"result","id":"7","session":"6","status":"applied","change":{"kind":"playback","playing":null,"active":{"load":{"session":"6","serial":"13"}}}}',
    'playback active position_ms required',
  );
  _rejects(
    '{"v":1,"kind":"result","id":"7","session":"6","status":"applied","change":{"kind":"playback","playing":null,"active":{"load":{"session":"6","serial":"13"},"position_ms":95000}}}',
    'playback active numeric position_ms',
  );
  _rejects(
    '{"v":1,"kind":"result","id":"7","session":"6","status":"applied","change":{"kind":"favorite"}}',
    'favorite requires item',
  );
  _rejects(
    '{"v":1,"kind":"result","id":"7","session":"6","status":"applied","change":{"kind":"favorite","item":{"kind":"track","id":"42","extra":0}}}',
    'unknown item field',
  );
  _rejects(
    '{"v":1,"kind":"result","id":"7","session":"6","status":"applied","change":{"kind":"favorite","item":{"kind":"track"}}}',
    'item id is required',
  );
  _rejects(
    '{"v":1,"kind":"result","id":"7","session":"6","status":"applied","change":{"kind":"favorite","item":{"kind":"other","id":"42"}}}',
    'unknown item kind',
  );
  _rejects(
    '{"v":1,"kind":"result","id":"7","session":"6","status":"applied","change":{"kind":"favorite","item":{"kind":"track","id":42}}}',
    'numeric item id',
  );
  _rejects(
    '{"v":1,"kind":"result","id":"7","session":"6","status":"applied","change":{"kind":"position","load":{"session":"6","serial":"12","extra":0}}}',
    'unknown load field',
  );
  _rejects(
    '{"v":1,"kind":"result","id":"7","session":"6","status":"applied","change":{"kind":"position","load":{"session":"6"}}}',
    'load serial is required',
  );
  _rejects(
    '{"v":1,"kind":"result","id":"7","session":"6","status":"applied","change":{"kind":"position","load":{"session":"6","serial":"12"},"seek_serial":"5"}}',
    'result position rejects event seek serial',
  );
  _rejects(
    '{"v":1,"kind":"event","session":"6","seq":"12","change":{"kind":"position","load":{"session":"6","serial":"12"},"seek_serial":"01"}}',
    'non-canonical event seek serial',
  );
  _rejects(
    '{"v":1,"kind":"result","id":"8","session":"6","status":"applied","change":null,"value":{"load":{"session":"6","serial":"12"},"target_ms":"90000","serial":"5","extra":0}}',
    'unknown seek field',
  );
  _rejects(
    '{"v":1,"kind":"result","id":"8","session":"6","status":"applied","change":null,"value":{"load":{"session":"6","serial":"12"},"target_ms":"90000"}}',
    'seek serial is required',
  );
  _rejects(
    '{"v":1,"kind":"result","id":"8","session":"6","status":"applied","change":null,"value":{"load":{"session":"6","serial":"12"},"target_ms":90000,"serial":"5"}}',
    'numeric seek target',
  );
  _rejects(
    '{"v":1,"kind":"result","id":"2","session":"6","status":"applied","change":null,"value":{"client":{"session":"6","generation":"3"},"active":null,"playing":null,"favorite":false,"extra":0}}',
    'unknown attach value field',
  );
  _rejects(
    '{"v":1,"kind":"result","id":"2","session":"6","status":"applied","change":null,"value":{"client":{"session":"6","generation":"3","extra":0},"active":null,"playing":null,"favorite":false}}',
    'unknown client field',
  );
  _rejects(
    '{"v":1,"kind":"result","id":"2","session":"6","status":"applied","change":null,"value":{"client":{"session":"6","generation":"3"},"active":null,"playing":null,"favorite":0}}',
    'numeric attach favorite',
  );
  _rejects(
    '{"v":1,"kind":"result","id":"2","session":"6","status":"applied","change":null,"value":{"client":{"session":"6","generation":"3"},"active":0,"playing":null,"favorite":false}}',
    'numeric attach active',
  );
  _rejects(
    '{"v":1,"kind":"result","id":"2","session":"6","status":"applied","change":null,"value":{"client":{"session":"6","generation":"3"},"active":null,"playing":0,"favorite":false}}',
    'numeric attach playing',
  );
  // Queue list malformed, unknown, duplicate, and mixed-shape rejections.
  _rejects(
    '{"v":1,"kind":"result","id":"27","session":"6","status":"applied","change":null,"value":{"entries":[],"selected":null}}',
    'queue.list requires active',
  );
  _rejects(
    '{"v":1,"kind":"result","id":"27","session":"6","status":"applied","change":null,"value":{"entries":[],"selected":null,"active":null,"extra":0}}',
    'unknown queue.list field',
  );
  _rejects(
    '{"v":1,"kind":"result","id":"27","session":"6","status":"applied","change":null,"value":{"entries":{},"selected":null,"active":null}}',
    'non-array queue.list entries',
  );
  _rejects(
    '{"v":1,"kind":"result","id":"27","session":"6","status":"applied","change":null,"value":{"entries":[{"entry":{"session":"6","serial":"1"}}],"selected":null,"active":null}}',
    'queue.list entry requires track_id',
  );
  _rejects(
    '{"v":1,"kind":"result","id":"27","session":"6","status":"applied","change":null,"value":{"entries":[{"entry":{"session":"6","serial":"1"},"track_id":"42","extra":1}],"selected":null,"active":null}}',
    'unknown queue.list entry field',
  );
  _rejects(
    '{"v":1,"kind":"result","id":"27","session":"6","status":"applied","change":null,"value":{"entries":[{"entry":{"session":"6","serial":"1"},"track_id":"42","track_id":"43"}],"selected":null,"active":null}}',
    'duplicate queue.list entry field',
  );
  _rejects(
    '{"v":1,"kind":"result","id":"27","session":"6","status":"applied","change":null,"value":{"entries":[],"selected":0,"active":null}}',
    'numeric queue.list selected',
  );
  _rejects(
    '{"v":1,"kind":"result","id":"27","session":"6","status":"applied","change":null,"value":{"entries":[],"selected":null,"active":null,"client":{"session":"6","generation":"1"}}}',
    'mixed queue.list and attach value fields',
  );
  // Enqueued and removed change rejections (reply and event).
  _rejects(
    '{"v":1,"kind":"result","id":"29","session":"6","status":"applied","change":{"kind":"enqueued","entry":{"session":"6","serial":"3"},"track_id":"42"}}',
    'enqueued requires queue_len',
  );
  _rejects(
    '{"v":1,"kind":"result","id":"29","session":"6","status":"applied","change":{"kind":"enqueued","entry":{"session":"6","serial":"3"},"track_id":"42","queue_len":"3","extra":0}}',
    'unknown enqueued field',
  );
  _rejects(
    '{"v":1,"kind":"event","session":"6","seq":"10","change":{"kind":"enqueued","entry":{"session":"6","serial":"3"},"track_id":"42","queue_len":"3","queue_len":"4"}}',
    'duplicate enqueued event field',
  );
  _rejects(
    '{"v":1,"kind":"result","id":"30","session":"6","status":"applied","change":{"kind":"removed","entry":{"session":"6","serial":"3"}}}',
    'removed requires queue_len',
  );
  _rejects(
    '{"v":1,"kind":"result","id":"30","session":"6","status":"applied","change":{"kind":"removed","entry":{"session":"6","serial":"3"},"queue_len":"2","track_id":"42"}}',
    'unknown removed field',
  );
  _rejects(
    '{"v":1,"kind":"event","session":"6","seq":"11","change":{"kind":"removed","entry":{"session":"6","serial":"3","serial":"4"},"queue_len":"2"}}',
    'duplicate removed entry field',
  );
  // Saved page value rejections.
  _rejects(
    '{"v":1,"kind":"result","id":"31","session":"6","status":"applied","change":null,"value":{"revision":"4","total":"2","has_more":true}}',
    'saved_page requires rows',
  );
  _rejects(
    '{"v":1,"kind":"result","id":"31","session":"6","status":"applied","change":null,"value":{"revision":"4","total":"2","has_more":true,"rows":[],"extra":0}}',
    'unknown saved_page field',
  );
  _rejects(
    '{"v":1,"kind":"result","id":"31","session":"6","status":"applied","change":null,"value":{"revision":"4","total":"2","has_more":"true","rows":[]}}',
    'non-bool saved_page has_more',
  );
  _rejects(
    '{"v":1,"kind":"result","id":"31","session":"6","status":"applied","change":null,"value":{"revision":"4","total":"2","has_more":false,"rows":{}}}',
    'non-array saved_page rows',
  );
  _rejects(
    '{"v":1,"kind":"result","id":"31","session":"6","status":"applied","change":null,"value":{"revision":"4","total":"1","has_more":false,"rows":[{"item":{"kind":"track","id":"42"},"favorite":1}]}}',
    'non-bool saved_page row favorite',
  );
  _rejects(
    '{"v":1,"kind":"result","id":"31","session":"6","status":"applied","change":null,"value":{"revision":"4","total":"1","has_more":false,"rows":[{"item":{"kind":"track","id":"42"},"favorite":false,"extra":0}]}}',
    'unknown saved_page row field',
  );
  _rejects(
    '{"v":1,"kind":"result","id":"31","session":"6","status":"applied","change":null,"value":{"revision":"4","revision":"5","total":"0","has_more":false,"rows":[]}}',
    'duplicate saved_page revision field',
  );
}

void _invalidU64() {
  const overflow = '18446744073709551616';
  for (final value in [
    '',
    '01',
    '+1',
    '-1',
    ' 1',
    '1 ',
    '1.0',
    '1e3',
    overflow,
    '999999999999999999999999999999999999999999',
  ]) {
    _rejects(
      '{"v":1,"kind":"result","id":"7","session":"$value","status":"applied","change":null}',
      'invalid session u64 "$value"',
    );
  }
  _rejects(
    '{"v":1,"kind":"result","id":"7","session":"6","status":"applied","change":{"kind":"favorite","item":{"kind":"track","id":"$overflow"}}}',
    'overflowing item id',
  );
  _rejects(
    '{"v":1,"kind":"result","id":"8","session":"6","status":"applied","change":null,"value":{"load":{"session":"6","serial":"$overflow"},"target_ms":"90000","serial":"5"}}',
    'overflowing seek load serial',
  );
  _rejects(
    '{"v":1,"kind":"result","id":"2","session":"6","status":"applied","change":null,"value":{"client":{"session":"6","generation":"$overflow"},"active":null,"playing":null,"favorite":false}}',
    'overflowing client generation',
  );
  _rejects(
    '{"v":1,"kind":"event","session":"6","seq":"$overflow","change":{"kind":"position","load":{"session":"6","serial":"12"}}}',
    'overflowing event seq',
  );
  _rejects(
    '{"v":1,"kind":"result","id":"27","session":"6","status":"applied","change":null,"value":{"entries":[{"entry":{"session":"6","serial":"1"},"track_id":"$overflow"}],"selected":null,"active":null}}',
    'overflowing queue.list track_id',
  );
  _rejects(
    '{"v":1,"kind":"result","id":"29","session":"6","status":"applied","change":{"kind":"enqueued","entry":{"session":"6","serial":"$overflow"},"track_id":"42","queue_len":"3"}}',
    'overflowing enqueued entry serial',
  );
  _rejects(
    '{"v":1,"kind":"result","id":"29","session":"6","status":"applied","change":{"kind":"enqueued","entry":{"session":"6","serial":"3"},"track_id":"42","queue_len":"$overflow"}}',
    'overflowing enqueued queue_len',
  );
  _rejects(
    '{"v":1,"kind":"result","id":"30","session":"6","status":"applied","change":{"kind":"removed","entry":{"session":"6","serial":"3"},"queue_len":"$overflow"}}',
    'overflowing removed queue_len',
  );
  _rejects(
    '{"v":1,"kind":"result","id":"31","session":"6","status":"applied","change":null,"value":{"revision":"$overflow","total":"0","has_more":false,"rows":[]}}',
    'overflowing saved_page revision',
  );
  _rejects(
    '{"v":1,"kind":"result","id":"31","session":"6","status":"applied","change":null,"value":{"revision":"4","total":"$overflow","has_more":false,"rows":[]}}',
    'overflowing saved_page total',
  );
  _rejects(
    '{"v":1,"kind":"result","id":"31","session":"6","status":"applied","change":null,"value":{"revision":"4","total":"1","has_more":false,"rows":[{"item":{"kind":"track","id":"$overflow"},"favorite":false}]}}',
    'overflowing saved_page row item id',
  );
}

Map<String, Object?> _object(Object? value) {
  if (value is! Map) throw StateError('expected an object, got $value');
  return value.cast<String, Object?>();
}

void _check(bool condition, String label) {
  if (!condition) throw StateError('check failed: $label');
}

void _rejects(String input, String label) {
  try {
    decodeReply(input);
  } on FormatException {
    return;
  } catch (error) {
    throw StateError('$label threw ${error.runtimeType}: $error');
  }
  throw StateError('$label was accepted');
}
