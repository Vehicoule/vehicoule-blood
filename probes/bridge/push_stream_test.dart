import 'dart:async';
import 'dart:ffi';

import 'client.dart';
import 'owner.dart';

// Push event stream probe: proves that BridgeClient.events broadcasts every
// validated event for the current attachment generation — both events returned
// from commands and host-pushed events injected via deliverPushEvent — while
// strictly fencing retired generations. Runs against the asynchronous
// owner-thread bridge (async.dylib) with a real Blood native WireOwner.
//
// Run with: dart probes/bridge/push_stream_test.dart ASYNC_DYLIB

Future<void> main(List<String> args) async {
  final lib = DynamicLibrary.open(args.single);
  await _commandEventsOnStream(lib);
  await _pushEventGenerationFencing(lib);
  await _reattachFencesRetiredGenerations(lib);
  await _replaceLoadReattachIsolation(lib);
  await _multiListenerAndClose(lib);
  print(
    'PASS push stream: command events, host push fencing, reattach recovery, '
    'load replacement isolation, multi-listener, clean close',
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

/// Real WireOwner + BridgeClient: favorite and seek confirmation emit events
/// on client.events with strictly increasing seq.
Future<void> _commandEventsOnStream(DynamicLibrary lib) async {
  final owner = WireOwner(lib, 41, shell: true);
  final client = BridgeClient(owner.exchange);
  final received = <BridgeEvent>[];
  final sub = client.events.listen(received.add);
  try {
    await client.connect('41');
    final snapshot = await client.attach();
    _check(snapshot.generation == '1', 'first attach generation 1');
    final item = ItemRef('track', '42');

    final fav = await client.setFavorite(item, true);
    _check(fav.changed, 'favorite changed');
    await Future<void>.delayed(Duration.zero);
    _check(received.length == 1, 'one favorite event on stream');
    _check(received[0].seq == '1', 'favorite event seq 1');
    _check(
      received[0].change['kind'] == 'favorite',
      'favorite event kind',
    );

    final load = snapshot.active!.load;
    final sought = await client.seek(load, '45000');
    _check(sought.confirmed, 'seek confirmed');
    await Future<void>.delayed(Duration.zero);
    _check(received.length == 2, 'two events on stream after seek');
    _check(received[1].seq == '2', 'seek event seq 2');
    _check(received[1].change['kind'] == 'position', 'seek event kind');
    _check(
      received[1].change['seek_serial'] == sought.serial,
      'seek event carries seek_serial',
    );

    // A no-op favorite emits no event.
    final noop = await client.setFavorite(item, true);
    _check(!noop.changed, 'no-op favorite');
    await Future<void>.delayed(Duration.zero);
    _check(received.length == 2, 'no event for no-op favorite');

    // Seq values are strictly increasing across the stream.
    for (var i = 1; i < received.length; i++) {
      _check(
        BigInt.parse(received[i].seq) > BigInt.parse(received[i - 1].seq),
        'strictly increasing seq at index $i',
      );
    }
  } finally {
    await sub.cancel();
    await client.close();
    client.detach();
    await owner.close();
  }
}

/// Host-pushed events for the current generation arrive on client.events;
/// stale-generation pushes are silently dropped.
Future<void> _pushEventGenerationFencing(DynamicLibrary lib) async {
  final owner = WireOwner(lib, 42, shell: true);
  final client = BridgeClient(owner.exchange);
  final received = <BridgeEvent>[];
  final sub = client.events.listen(received.add);
  try {
    await client.connect('42');
    await client.attach();
    final generation = client.generation!;

    // Current-generation push arrives.
    client.deliverPushEvent(generation, _fakeEvent('90', 'favorite'));
    await Future<void>.delayed(Duration.zero);
    _check(received.length == 1, 'current-generation push delivered');
    _check(received[0].seq == '90', 'push event seq preserved');

    // Retired-generation push is silently dropped.
    client.deliverPushEvent('999', _fakeEvent('91', 'favorite'));
    client.deliverPushEvent('0', _fakeEvent('92', 'favorite'));
    await Future<void>.delayed(Duration.zero);
    _check(received.length == 1, 'stale-generation pushes dropped');

    // While detached, every push is dropped.
    client.detach();
    client.deliverPushEvent(generation, _fakeEvent('93', 'favorite'));
    await Future<void>.delayed(Duration.zero);
    _check(received.length == 1, 'push while detached dropped');

    // After reattach, the old generation is retired; only the new one passes.
    await client.connect('42');
    await client.attach();
    final newGeneration = client.generation!;
    _check(newGeneration != generation, 'reattach bumps generation');
    client.deliverPushEvent(generation, _fakeEvent('94', 'favorite'));
    client.deliverPushEvent(newGeneration, _fakeEvent('95', 'favorite'));
    await Future<void>.delayed(Duration.zero);
    _check(received.length == 2, 'only new-generation push after reattach');
    _check(received[1].seq == '95', 'new-generation push seq');
  } finally {
    await sub.cancel();
    await client.close();
    client.detach();
    await owner.close();
  }
}

/// Reattachment across a live load replacement: subscribers observe only
/// current-generation events with zero leaks from prior generations.
Future<void> _reattachFencesRetiredGenerations(DynamicLibrary lib) async {
  final owner = WireOwner(lib, 43, shell: true);
  final client = BridgeClient(owner.exchange);
  final received = <BridgeEvent>[];
  final sub = client.events.listen(received.add);
  try {
    await client.connect('43');
    await client.attach();
    final gen1 = client.generation!;
    final item = ItemRef('track', '42');

    // Generate a real event on generation 1.
    await client.setFavorite(item, true);
    await Future<void>.delayed(Duration.zero);
    _check(received.length == 1, 'generation 1 event delivered');
    final seqAfterGen1 = received.length;

    // Reattach: generation bumps, prior generation is retired.
    final second = await client.attach();
    final gen2 = client.generation!;
    _check(gen2 != gen1, 'reattach bumps generation');
    _check(second.generation == gen2, 'snapshot carries new generation');

    // Pushes tagged with the retired generation are dropped.
    client.deliverPushEvent(gen1, _fakeEvent('80', 'favorite'));
    await Future<void>.delayed(Duration.zero);
    _check(
      received.length == seqAfterGen1,
      'retired-generation push dropped after reattach',
    );

    // Pushes tagged with the current generation arrive.
    client.deliverPushEvent(gen2, _fakeEvent('81', 'favorite'));
    await Future<void>.delayed(Duration.zero);
    _check(received.length == seqAfterGen1 + 1, 'current-generation push');
    _check(received.last.seq == '81', 'current-generation push seq');

    // Real command events on the new generation also arrive.
    await client.setFavorite(item, false);
    await Future<void>.delayed(Duration.zero);
    _check(
      received.length == seqAfterGen1 + 2,
      'command event on new generation',
    );
    _check(
      received.last.change['kind'] == 'favorite',
      'new generation command event kind',
    );
  } finally {
    await sub.cancel();
    await client.close();
    client.detach();
    await owner.close();
  }
}

/// Live load replacement (vc_wire_replace_load) followed by reattach:
/// subscribers observe only current-generation events, strictly increasing
/// seq, zero leaked events from the prior load/generation.
Future<void> _replaceLoadReattachIsolation(DynamicLibrary lib) async {
  final owner = WireOwner(lib, 44, shell: true);
  final client = BridgeClient(owner.exchange);
  final received = <BridgeEvent>[];
  final sub = client.events.listen(received.add);
  try {
    await client.connect('44');
    final first = await client.attach();
    final gen1 = client.generation!;
    final load1 = first.active!.load;
    _check(load1.serial == '1', 'initial load serial 1');
    final item = ItemRef('track', '42');

    // Event on generation 1 / load 1.
    await client.setFavorite(item, true);
    await Future<void>.delayed(Duration.zero);
    _check(received.length == 1, 'load 1 event delivered');

    // Live load replacement on the owner thread.
    final newSerial = await owner.replaceLoad();
    _check(newSerial == '2', 'load replaced to serial 2');

    // Reattach onto the new load; generation bumps.
    final second = await client.attach();
    final gen2 = client.generation!;
    _check(gen2 != gen1, 'generation bumped after load replacement');
    _check(
      second.active?.load.serial == '2',
      'reattached onto load 2',
    );

    // Stale generation and stale load pushes are dropped.
    client.deliverPushEvent(gen1, _fakeEvent('70', 'position'));
    await Future<void>.delayed(Duration.zero);
    _check(received.length == 1, 'stale generation push dropped');

    // A seek on the old load is refused (stale_load) and emits nothing.
    var refused = false;
    try {
      await client.seek(load1, '50000');
    } on BridgeRefusedException catch (error) {
      refused = error.refusal == 'stale_load';
    }
    _check(refused, 'stale load seek refused');
    await Future<void>.delayed(Duration.zero);
    _check(received.length == 1, 'refused seek emitted no event');

    // A seek on the new load succeeds and emits exactly one event.
    final load2 = second.active!.load;
    final sought = await client.seek(load2, '95000');
    _check(sought.confirmed, 'load 2 seek confirmed');
    await Future<void>.delayed(Duration.zero);
    _check(received.length == 2, 'exactly one load 2 event');
    final eventLoad = received[1].change['load'] as Map<String, Object?>;
    _check(eventLoad['serial'] == '2', 'event carries load 2');
    _check(
      BigInt.parse(received[1].seq) > BigInt.parse(received[0].seq),
      'seq strictly increasing across load replacement',
    );

    // Current-generation push after load replacement arrives.
    client.deliverPushEvent(gen2, _fakeEvent('71', 'position'));
    await Future<void>.delayed(Duration.zero);
    _check(received.length == 3, 'current-generation push after replace');
  } finally {
    await sub.cancel();
    await client.close();
    client.detach();
    await owner.close();
  }
}

/// Multiple subscribers each observe the same current-generation events.
/// After close(), no further events are emitted and subscribers see done.
Future<void> _multiListenerAndClose(DynamicLibrary lib) async {
  final owner = WireOwner(lib, 45, shell: true);
  final client = BridgeClient(owner.exchange);
  final listenerA = <BridgeEvent>[];
  final listenerB = <BridgeEvent>[];
  final doneA = Completer<void>();
  final doneB = Completer<void>();
  final subA = client.events.listen(
    listenerA.add,
    onDone: () => doneA.complete(),
  );
  final subB = client.events.listen(
    listenerB.add,
    onDone: () => doneB.complete(),
  );
  try {
    await client.connect('45');
    await client.attach();
    final generation = client.generation!;
    final item = ItemRef('track', '42');

    // Both subscribers see the same command event.
    await client.setFavorite(item, true);
    await Future<void>.delayed(Duration.zero);
    _check(listenerA.length == 1, 'listener A saw command event');
    _check(listenerB.length == 1, 'listener B saw command event');
    _check(
      listenerA[0].seq == listenerB[0].seq,
      'both listeners see same seq',
    );

    // Both subscribers see the same host-pushed event.
    client.deliverPushEvent(generation, _fakeEvent('60', 'favorite'));
    await Future<void>.delayed(Duration.zero);
    _check(listenerA.length == 2, 'listener A saw push event');
    _check(listenerB.length == 2, 'listener B saw push event');
    _check(listenerA[1].seq == '60', 'listener A push seq');
    _check(listenerB[1].seq == '60', 'listener B push seq');

    // Stale-generation push reaches neither subscriber.
    client.deliverPushEvent('0', _fakeEvent('61', 'favorite'));
    await Future<void>.delayed(Duration.zero);
    _check(listenerA.length == 2, 'listener A isolated from stale push');
    _check(listenerB.length == 2, 'listener B isolated from stale push');

    // Close: subscribers receive done; further events are not emitted.
    await client.close();
    await doneA.future.timeout(const Duration(seconds: 5));
    await doneB.future.timeout(const Duration(seconds: 5));

    client.deliverPushEvent(generation, _fakeEvent('62', 'favorite'));
    await client.setFavorite(item, false);
    await Future<void>.delayed(Duration.zero);
    await Future<void>.delayed(Duration.zero);
    _check(listenerA.length == 2, 'no post-close events on listener A');
    _check(listenerB.length == 2, 'no post-close events on listener B');

    await subA.cancel();
    await subB.cancel();
  } finally {
    await subA.cancel();
    await subB.cancel();
    client.detach();
    await owner.close();
  }
}
