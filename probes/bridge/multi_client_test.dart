import 'dart:async';
import 'dart:ffi';

import 'client.dart';
import 'owner.dart';

// Multi-client reattach probe: two concurrent BridgeClient instances
// (Window A and Tab B) share one live native WireOwner session over
// owner.exchange, drawing request ids from one shared BridgeIdCounter because
// the host refuses any id that does not increase past every id previously seen
// on the session.
//
// Proves:
// a) Window A attaches (generation 1) and mutates favorite + saved state via
//    API v1 (favorite.set, save.set) and seeks; the seek stays in flight while
//    Tab B connects and attaches, and still applies because the host processes
//    commands in enqueue order.
// b) Tab B attaches on the same session (generation 2), immediately sees
//    Window A's committed favorite + position, then issues playback.pause,
//    playback.play, a seek and save.set(false) (D30 unsave while playing).
// c) Window A's stale-generation command is refused with stale_client without
//    corrupting state; pushes tagged with the retired generation 1 are
//    dropped on Tab B.
// d) Window A reattaches (generation 3), observes Tab B's committed state with
//    zero missed transitions, and push events on generation 3 arrive cleanly
//    while retired generations 1 and 2 stay fenced out.
//
// Run with: dart probes/bridge/multi_client_test.dart ASYNC_DYLIB

Future<void> main(List<String> args) async {
  final lib = DynamicLibrary.open(args.single);
  final owner = WireOwner(lib, 46, shell: true);
  final ids = BridgeIdCounter();
  final windowA = BridgeClient(owner.exchange, ids: ids);
  final tabB = BridgeClient(owner.exchange, ids: ids);
  final eventsA = <BridgeEvent>[];
  final eventsB = <BridgeEvent>[];
  final subA = windowA.events.listen(eventsA.add);
  final subB = tabB.events.listen(eventsB.add);
  const session = '46';
  final item = ItemRef('track', '42');
  try {
    // (a) Window A attaches as generation 1 and commits favorite + save.
    await windowA.connect(session);
    final first = await windowA.attach();
    _check(first.generation == '1', 'window A attaches as generation 1');
    _check(first.favorite == false, 'initial favorite false');
    final load1 = first.active!.load;
    _check(load1.serial == '1', 'initial load serial 1');
    _check(first.playing?.id == '42', 'initial playing item track 42');

    final fav = await windowA.setFavorite(item, true);
    _check(fav.changed, 'window A favorite changed');
    final save = await windowA.setSaved(item, true);
    _check(save.changed && save.saved == true, 'window A save applied');

    // Concurrency: the generation-1 seek is enqueued, then Tab B connects and
    // attaches (bumping the generation) while the seek is still in flight.
    // The host processes commands in enqueue order, so the seek still applies
    // before the bump and Tab B's snapshot already sees its result.
    final seekFuture = windowA.seek(load1, '30000');
    await tabB.connect(session);
    final second = await tabB.attach();
    final sought = await seekFuture;
    _check(
      sought.confirmed && sought.targetMs == '30000',
      'window A in-flight seek confirmed',
    );
    await Future<void>.delayed(Duration.zero);
    _check(eventsA.length == 3, 'window A saw favorite, saved, position events');
    _check(eventsA[0].change['kind'] == 'favorite', 'event A0 favorite');
    _check(eventsA[1].change['kind'] == 'saved', 'event A1 saved');
    _check(eventsA[2].change['kind'] == 'position', 'event A2 position');

    // (b) Tab B attached as generation 2 and immediately sees Window A's
    // committed favorite + position.
    _check(second.generation == '2', 'tab B attaches as generation 2');
    _check(second.favorite == true, 'tab B sees window A favorite');
    _check(second.active?.load == load1, 'tab B sees the same load');
    _check(
      second.active?.positionMs == '30000',
      'tab B sees window A sought position',
    );

    // Tab B pauses, plays, seeks and unsaves while playing (D30).
    final paused = await tabB.pause(load1);
    _check(
      paused.changed && paused.playing == null && paused.active == null,
      'tab B pause applied with null playing/active',
    );
    final played = await tabB.play(load1);
    _check(played.changed, 'tab B play applied');
    _check(played.playing?.id == '42', 'tab B play reports track 42');
    final load2 = played.active!.load;
    _check(load2.serial == '2', 'tab B play allocated load serial 2');
    _check(
      played.active?.positionMs == '30000',
      'tab B play preserved the position',
    );
    final soughtB = await tabB.seek(load2, '45000');
    _check(
      soughtB.confirmed && soughtB.targetMs == '45000',
      'tab B seek confirmed on load 2',
    );
    final unsaved = await tabB.setSaved(item, false);
    _check(
      unsaved.changed && unsaved.saved == false,
      'tab B unsave applied while playing',
    );
    await Future<void>.delayed(Duration.zero);
    _check(eventsB.length == 4, 'tab B saw pause, play, position, unsaved');
    _check(eventsB[0].change['kind'] == 'playback', 'event B0 playback');
    _check(eventsB[1].change['kind'] == 'playback', 'event B1 playback');
    _check(eventsB[2].change['kind'] == 'position', 'event B2 position');
    _check(eventsB[3].change['kind'] == 'unsaved', 'event B3 unsaved');

    // (c) Window A's stale-generation command is refused without side effects.
    var refusedA = false;
    try {
      await windowA.setFavorite(item, false);
    } on BridgeRefusedException catch (error) {
      refusedA = error.refusal == 'stale_client';
    }
    _check(refusedA, 'window A stale generation refused stale_client');

    // Pushes tagged with the retired generation 1 are dropped on Tab B.
    tabB.deliverPushEvent('1', _fakeEvent('90', 'favorite'));
    await Future<void>.delayed(Duration.zero);
    _check(eventsB.length == 4, 'retired generation 1 push dropped on tab B');

    // Tab B probes that the refused command left the favorite untouched: a
    // repeated setFavorite(true) is a no-op only if the favorite is still true.
    final probeB = await tabB.setFavorite(item, true);
    _check(!probeB.changed, 'refused command did not corrupt the favorite');

    // (d) Window A reattaches as generation 3 and reconverges onto Tab B's
    // committed state with zero missed transitions.
    final third = await windowA.attach();
    _check(third.generation == '3', 'window A reattaches as generation 3');
    _check(third.favorite == true, 'window A sees the preserved favorite');
    _check(third.playing?.id == '42', 'window A sees track 42 playing');
    _check(third.active?.load == load2, 'window A sees tab B load 2');
    _check(
      third.active?.positionMs == '45000',
      'window A sees tab B sought position',
    );

    // The D30 unsave persisted: a repeated save.set(false) is a no-op only if
    // Tab B's unsave is still committed.
    final noopSave = await windowA.setSaved(item, false);
    _check(!noopSave.changed, 'tab B unsave persisted (noop probe)');

    // A real command event on generation 3 arrives cleanly.
    final refav = await windowA.setFavorite(item, false);
    _check(refav.changed, 'window A favorite change on generation 3');
    await Future<void>.delayed(Duration.zero);
    _check(eventsA.length == 4, 'window A saw the generation 3 event');
    _check(eventsA.last.seq == '8', 'generation 3 event seq 8');
    _check(eventsA.last.change['kind'] == 'favorite', 'generation 3 event kind');

    // Push fencing on generation 3: the current generation arrives, retired
    // generations 1 and 2 stay fenced out.
    windowA.deliverPushEvent('3', _fakeEvent('91', 'favorite'));
    windowA.deliverPushEvent('1', _fakeEvent('92', 'favorite'));
    windowA.deliverPushEvent('2', _fakeEvent('93', 'favorite'));
    await Future<void>.delayed(Duration.zero);
    _check(eventsA.length == 5, 'only the generation 3 push was delivered');
    _check(eventsA.last.seq == '91', 'generation 3 push seq preserved');

    // Tab B's generation 2 is retired host-side now: its next command is
    // refused, and Window A probes that the refusal changed nothing.
    var refusedB = false;
    try {
      await tabB.setFavorite(item, true);
    } on BridgeRefusedException catch (error) {
      refusedB = error.refusal == 'stale_client';
    }
    _check(refusedB, 'tab B stale generation refused after window A reattach');
    final probeA = await windowA.setFavorite(item, false);
    _check(!probeA.changed, 'tab B refusal did not corrupt the favorite');
  } finally {
    await subA.cancel();
    await subB.cancel();
    await windowA.close();
    await tabB.close();
    windowA.detach();
    tabB.detach();
    await owner.close();
  }
  print(
    'PASS multi-client: shared session ids, generation 1/2/3 reattach, '
    'save.set + playback ops, stale_client fencing, push generation fencing',
  );
}

void _check(bool condition, String label) {
  if (!condition) throw StateError('check failed: $label');
}

BridgeEvent _fakeEvent(String seq, String kind) => BridgeEvent(
  seq: seq,
  change: <String, Object?>{
    'kind': kind,
    'item': <String, Object?>{'kind': 'track', 'id': '42'},
  },
);
