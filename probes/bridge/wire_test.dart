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

  // queue.move and queue.mode results + events
  final queueMoved = decodeReply(
    '{"v":1,"kind":"result","id":"32","session":"6","status":"applied","change":{"kind":"queue_moved","entry":{"session":"6","serial":"2"},"before":{"session":"6","serial":"1"}}}',
  );
  _check(_object(queueMoved['change'])['kind'] == 'queue_moved', 'queue_moved');
  final queueMovedEndEvent = decodeReply(
    '{"v":1,"kind":"event","session":"6","seq":"13","change":{"kind":"queue_moved","entry":{"session":"6","serial":"1"},"before":null}}',
  );
  _check(
    _object(queueMovedEndEvent['change'])['before'] == null,
    'queue_moved null before',
  );
  final queueMode = decodeReply(
    '{"v":1,"kind":"result","id":"33","session":"6","status":"applied","change":{"kind":"queue_mode","shuffle":true,"repeat":"all"}}',
  );
  _check(_object(queueMode['change'])['shuffle'] == true, 'queue_mode shuffle');
  _check(_object(queueMode['change'])['repeat'] == 'all', 'queue_mode repeat');
  final queueModeEvent = decodeReply(
    '{"v":1,"kind":"event","session":"6","seq":"14","change":{"kind":"queue_mode","shuffle":false,"repeat":"one"}}',
  );
  _check(
    _object(queueModeEvent['change'])['repeat'] == 'one',
    'queue_mode event repeat',
  );

  // playlist.list, playlist.page, create, rename, add, remove, move
  final playlistList = decodeReply(
    '{"v":1,"kind":"result","id":"34","session":"6","status":"applied","change":null,"value":{"playlists":[{"id":"1","name":"Road","revision":"2","count":"3"}]}}',
  );
  final playlists = _object(playlistList['value'])['playlists'] as List;
  _check(playlists.length == 1, 'playlist.list length');
  _check(_object(playlists[0])['name'] == 'Road', 'playlist.list name');
  final playlistPage = decodeReply(
    '{"v":1,"kind":"result","id":"35","session":"6","status":"applied","change":null,"value":{"rows":[{"entry":{"session":"6","serial":"1"},"track_id":"42"}],"total":"2","has_more":true}}',
  );
  final plPageVal = _object(playlistPage['value']);
  _check(plPageVal['total'] == '2' && plPageVal['has_more'] == true, 'playlist.page');
  final plCreated = decodeReply(
    '{"v":1,"kind":"result","id":"36","session":"6","status":"applied","change":{"kind":"playlist_created","playlist":"1","name":"Road","revision":"1"}}',
  );
  _check(
    _object(plCreated['change'])['kind'] == 'playlist_created',
    'playlist_created',
  );
  final plRenamedEvent = decodeReply(
    '{"v":1,"kind":"event","session":"6","seq":"15","change":{"kind":"playlist_renamed","playlist":"1","name":"Night","revision":"2"}}',
  );
  _check(
    _object(plRenamedEvent['change'])['name'] == 'Night',
    'playlist_renamed event',
  );
  final plAdded = decodeReply(
    '{"v":1,"kind":"result","id":"37","session":"6","status":"applied","change":{"kind":"playlist_added","playlist":"1","entry":{"session":"6","serial":"1"},"track_id":"42","revision":"3"}}',
  );
  _check(
    _object(plAdded['change'])['track_id'] == '42',
    'playlist_added track_id',
  );
  final plRemovedEvent = decodeReply(
    '{"v":1,"kind":"event","session":"6","seq":"16","change":{"kind":"playlist_removed","playlist":"1","entry":{"session":"6","serial":"1"},"revision":"4"}}',
  );
  _check(
    _object(plRemovedEvent['change'])['kind'] == 'playlist_removed',
    'playlist_removed event',
  );
  final plMoved = decodeReply(
    '{"v":1,"kind":"result","id":"38","session":"6","status":"applied","change":{"kind":"playlist_moved","playlist":"1","entry":{"session":"6","serial":"2"},"before":null,"revision":"5"}}',
  );
  _check(
    _object(plMoved['change'])['before'] == null,
    'playlist_moved null before',
  );
  final plMovedBeforeEvent = decodeReply(
    '{"v":1,"kind":"event","session":"6","seq":"17","change":{"kind":"playlist_moved","playlist":"1","entry":{"session":"6","serial":"2"},"before":{"session":"6","serial":"1"},"revision":"6"}}',
  );
  _check(
    _object(_object(plMovedBeforeEvent['change'])['before'])['serial'] == '1',
    'playlist_moved before serial',
  );

  // bookmark.list, bookmark.add, bookmark.remove
  final bookmarkList = decodeReply(
    '{"v":1,"kind":"result","id":"39","session":"6","status":"applied","change":null,"value":{"bookmarks":[{"id":"1","name":"Intro","edition":"7","kind":"passage","section":"2","offset":"14"},{"id":"2","name":"Cover","edition":"8","kind":"page","page":"5"}]}}',
  );
  final bookmarks = _object(bookmarkList['value'])['bookmarks'] as List;
  _check(bookmarks.length == 2, 'bookmark.list count');
  _check(_object(bookmarks[0])['section'] == '2', 'passage bookmark section');
  _check(_object(bookmarks[1])['page'] == '5', 'page bookmark page');
  final bmAdded = decodeReply(
    '{"v":1,"kind":"result","id":"40","session":"6","status":"applied","change":{"kind":"bookmark_added","id":"1","name":"Intro","edition":"7"}}',
  );
  _check(_object(bmAdded['change'])['name'] == 'Intro', 'bookmark_added');
  final bmRemovedEvent = decodeReply(
    '{"v":1,"kind":"event","session":"6","seq":"18","change":{"kind":"bookmark_removed","id":"1"}}',
  );
  _check(_object(bmRemovedEvent['change'])['id'] == '1', 'bookmark_removed');

  // settings.get and settings.set
  final settingsGet = decodeReply(
    '{"v":1,"kind":"result","id":"41","session":"6","status":"applied","change":null,"value":{"language":"en","theme":"system","region":"world","disabled_providers":["2","9"]}}',
  );
  final settingsVal = _object(settingsGet['value']);
  _check(settingsVal['language'] == 'en', 'settings language');
  _check(settingsVal['theme'] == 'system', 'settings theme');
  _check(settingsVal['region'] == 'world', 'settings region');
  _check((settingsVal['disabled_providers'] as List).length == 2, 'settings disabled');
  final settingsEvent = decodeReply(
    '{"v":1,"kind":"event","session":"6","seq":"19","change":{"kind":"settings","language":"fr","theme":"graphite","region":"FR","disabled_providers":[]}}',
  );
  _check(_object(settingsEvent['change'])['theme'] == 'graphite', 'settings event');

  // New refusal codes
  for (final code in [
    'missing_playlist',
    'missing_occurrence',
    'invalid_name',
    'stale_revision',
    'invalid_setting',
  ]) {
    final r = decodeReply(
      '{"v":1,"kind":"result","id":"42","session":"6","status":"refused","refusal":"$code"}',
    );
    _check(r['refusal'] == code, 'refusal $code');
  }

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
  // queue_moved and queue_mode rejections.
  _rejects(
    '{"v":1,"kind":"result","id":"32","session":"6","status":"applied","change":{"kind":"queue_moved","entry":{"session":"6","serial":"2"}}}',
    'queue_moved requires before key',
  );
  _rejects(
    '{"v":1,"kind":"result","id":"32","session":"6","status":"applied","change":{"kind":"queue_moved","entry":{"session":"6","serial":"2"},"before":null,"extra":1}}',
    'unknown queue_moved field',
  );
  _rejects(
    '{"v":1,"kind":"result","id":"33","session":"6","status":"applied","change":{"kind":"queue_mode","shuffle":1,"repeat":"off"}}',
    'non-bool queue_mode shuffle',
  );
  _rejects(
    '{"v":1,"kind":"result","id":"33","session":"6","status":"applied","change":{"kind":"queue_mode","shuffle":false,"repeat":"loop"}}',
    'invalid queue_mode repeat enum',
  );
  _rejects(
    '{"v":1,"kind":"result","id":"33","session":"6","status":"applied","change":{"kind":"queue_mode","shuffle":false,"repeat":"off","extra":0}}',
    'unknown queue_mode field',
  );
  // playlist.list, playlist.page, and playlist_* change rejections.
  _rejects(
    '{"v":1,"kind":"result","id":"34","session":"6","status":"applied","change":null,"value":{"playlists":[],"extra":0}}',
    'unknown playlist.list field',
  );
  _rejects(
    '{"v":1,"kind":"result","id":"34","session":"6","status":"applied","change":null,"value":{"playlists":[{"id":"1","name":"A","revision":"1"}]}}',
    'playlist.list summary requires count',
  );
  _rejects(
    '{"v":1,"kind":"result","id":"34","session":"6","status":"applied","change":null,"value":{"playlists":[{"id":"1","name":123,"revision":"1","count":"0"}]}}',
    'playlist.list non-string name',
  );
  _rejects(
    '{"v":1,"kind":"result","id":"35","session":"6","status":"applied","change":null,"value":{"rows":[],"total":"0"}}',
    'playlist.page requires has_more',
  );
  _rejects(
    '{"v":1,"kind":"result","id":"35","session":"6","status":"applied","change":null,"value":{"rows":[{"item":{"kind":"track","id":"42"},"favorite":true}],"total":"1","has_more":false}}',
    'playlist.page rejects saved_page row shape',
  );
  _rejects(
    '{"v":1,"kind":"result","id":"36","session":"6","status":"applied","change":{"kind":"playlist_created","playlist":"1","name":"A"}}',
    'playlist_created requires revision',
  );
  _rejects(
    '{"v":1,"kind":"result","id":"36","session":"6","status":"applied","change":{"kind":"playlist_renamed","playlist":"1","name":"A","revision":"2","extra":0}}',
    'unknown playlist_renamed field',
  );
  _rejects(
    '{"v":1,"kind":"result","id":"37","session":"6","status":"applied","change":{"kind":"playlist_added","playlist":"1","entry":{"session":"6","serial":"1"},"revision":"2"}}',
    'playlist_added requires track_id',
  );
  _rejects(
    '{"v":1,"kind":"result","id":"37","session":"6","status":"applied","change":{"kind":"playlist_removed","playlist":"1","entry":{"session":"6","serial":"1"},"track_id":"42","revision":"2"}}',
    'playlist_removed rejects track_id',
  );
  _rejects(
    '{"v":1,"kind":"result","id":"38","session":"6","status":"applied","change":{"kind":"playlist_moved","playlist":"1","entry":{"session":"6","serial":"1"},"revision":"2"}}',
    'playlist_moved requires before key',
  );
  // bookmark.list, bookmark_added, bookmark_removed rejections.
  _rejects(
    '{"v":1,"kind":"result","id":"39","session":"6","status":"applied","change":null,"value":{"bookmarks":[],"extra":0}}',
    'unknown bookmark.list field',
  );
  _rejects(
    '{"v":1,"kind":"result","id":"39","session":"6","status":"applied","change":null,"value":{"bookmarks":[{"id":"1","name":"A","edition":"7","kind":"passage","section":"1","offset":"2","page":"3"}]}}',
    'passage bookmark rejects page field',
  );
  _rejects(
    '{"v":1,"kind":"result","id":"39","session":"6","status":"applied","change":null,"value":{"bookmarks":[{"id":"2","name":"B","edition":"7","kind":"page","page":"3","section":"1"}]}}',
    'page bookmark rejects section field',
  );
  _rejects(
    '{"v":1,"kind":"result","id":"39","session":"6","status":"applied","change":null,"value":{"bookmarks":[{"id":"2","name":"B","edition":"7","kind":"unknown","page":"3"}]}}',
    'unknown bookmark kind',
  );
  _rejects(
    '{"v":1,"kind":"result","id":"40","session":"6","status":"applied","change":{"kind":"bookmark_added","id":"1","name":"A"}}',
    'bookmark_added requires edition',
  );
  _rejects(
    '{"v":1,"kind":"result","id":"40","session":"6","status":"applied","change":{"kind":"bookmark_removed","id":"1","extra":0}}',
    'unknown bookmark_removed field',
  );
  // settings.get and settings change rejections.
  _rejects(
    '{"v":1,"kind":"result","id":"41","session":"6","status":"applied","change":null,"value":{"language":"en","theme":"dark","region":"world","disabled_providers":[]}}',
    'invalid settings theme enum',
  );
  _rejects(
    '{"v":1,"kind":"result","id":"41","session":"6","status":"applied","change":null,"value":{"language":"en","theme":"system","region":"world"}}',
    'settings.get requires disabled_providers',
  );
  _rejects(
    '{"v":1,"kind":"result","id":"41","session":"6","status":"applied","change":null,"value":{"language":"en","theme":"system","region":"world","disabled_providers":"2"}}',
    'non-array settings disabled_providers',
  );
  _rejects(
    '{"v":1,"kind":"event","session":"6","seq":"19","change":{"kind":"settings","language":"en","theme":"obsidian","region":"world","disabled_providers":[]}}',
    'invalid settings event theme enum',
  );
  _rejects(
    '{"v":1,"kind":"event","session":"6","seq":"19","change":{"kind":"settings","language":"en","theme":"zinc","region":"world","disabled_providers":[],"extra":1}}',
    'unknown settings event field',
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
  _rejects(
    '{"v":1,"kind":"result","id":"32","session":"6","status":"applied","change":{"kind":"queue_moved","entry":{"session":"6","serial":"1"},"before":{"session":"6","serial":"$overflow"}}}',
    'overflowing queue_moved before serial',
  );
  _rejects(
    '{"v":1,"kind":"result","id":"34","session":"6","status":"applied","change":null,"value":{"playlists":[{"id":"$overflow","name":"A","revision":"1","count":"0"}]}}',
    'overflowing playlist summary id',
  );
  _rejects(
    '{"v":1,"kind":"result","id":"35","session":"6","status":"applied","change":null,"value":{"rows":[{"entry":{"session":"6","serial":"1"},"track_id":"$overflow"}],"total":"1","has_more":false}}',
    'overflowing playlist.page track_id',
  );
  _rejects(
    '{"v":1,"kind":"result","id":"36","session":"6","status":"applied","change":{"kind":"playlist_created","playlist":"1","name":"A","revision":"$overflow"}}',
    'overflowing playlist_created revision',
  );
  _rejects(
    '{"v":1,"kind":"result","id":"39","session":"6","status":"applied","change":null,"value":{"bookmarks":[{"id":"1","name":"A","edition":"7","kind":"passage","section":"$overflow","offset":"0"}]}}',
    'overflowing passage bookmark section',
  );
  _rejects(
    '{"v":1,"kind":"result","id":"39","session":"6","status":"applied","change":null,"value":{"bookmarks":[{"id":"1","name":"A","edition":"7","kind":"page","page":"$overflow"}]}}',
    'overflowing page bookmark page',
  );
  _rejects(
    '{"v":1,"kind":"result","id":"40","session":"6","status":"applied","change":{"kind":"bookmark_removed","id":"$overflow"}}',
    'overflowing bookmark_removed id',
  );
  _rejects(
    '{"v":1,"kind":"result","id":"41","session":"6","status":"applied","change":null,"value":{"language":"en","theme":"system","region":"world","disabled_providers":["$overflow"]}}',
    'overflowing settings disabled_providers element',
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
