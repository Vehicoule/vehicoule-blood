import 'dart:async';
import 'dart:convert';
import 'dart:ffi';

import 'client.dart';
import 'lifecycle.dart';
import 'owner.dart';

Future<void> main(List<String> args) async {
  final lib = DynamicLibrary.open(args.single);
  final gate = lib.lookupFunction<Void Function(Bool), void Function(bool)>(
    'vca_set_gate',
  );
  final owner = WireOwner(lib, 6, shell: true);
  var staleOnce = false;
  var staleSeekOnce = false;
  String? staleOpOnce;
  final emitted = <BridgeEvent>[];
  final client = BridgeClient((payload) {
    final command = jsonDecode(payload);
    if (staleOnce && command['op'] == 'favorite.set') {
      staleOnce = false;
      command['client']['generation'] = '0';
      return owner.exchange(jsonEncode(command));
    }
    if (staleSeekOnce && command['op'] == 'seek') {
      staleSeekOnce = false;
      command['client']['generation'] = '0';
      return owner.exchange(jsonEncode(command));
    }
    if (staleOpOnce != null && command['op'] == staleOpOnce) {
      staleOpOnce = null;
      command['client']['generation'] = '0';
      return owner.exchange(jsonEncode(command));
    }
    return owner.exchange(payload);
  }, onEvent: emitted.add);
  final item = ItemRef('track', '42');
  final life = ShellLifecycle(client, '6', item);
  try {
    final initial = await life.resume();
    if (initial.favorite || initial.active?.positionMs != '0') {
      throw StateError('Expected empty favorite and 0 ms position');
    }
    gate(true);
    final direct = client.setFavorite(item, true);
    final retired = direct.then(
      (_) => false,
      onError: (Object e) => e is BridgeRetiredException,
    );
    final reconnect = client.reconnect('6');
    gate(false);
    await reconnect;
    if (!await retired || !(await client.attach()).favorite)
      throw StateError('Expected retired reply and applied mutation');
    gate(true);
    final write = life.setFavorite(false);
    await Future<void>.delayed(Duration.zero);
    final resume = life.resume();
    gate(false);
    if (!(await write).changed || (await resume).favorite)
      throw StateError('Resume raced write');
    gate(true);
    final attach = life.resume();
    final queued = life.setFavorite(true);
    final sought = life.seek('45000');
    gate(false);
    if ((await attach).favorite || !(await queued).changed)
      throw StateError('Write raced resume');
    final seekRes = await sought;
    if (!seekRes.confirmed || seekRes.targetMs != '45000')
      throw StateError('Seek did not confirm');
    if ((await life.resume()).active?.positionMs != '45000')
      throw StateError('Resume lost sought position');
    staleOnce = true;
    final generation = client.generation;
    if (!(await life.setFavorite(false)).changed ||
        generation == client.generation) {
      throw StateError('Expected one reattach after stale client');
    }
    staleSeekOnce = true;
    final seekGen = client.generation;
    final retriedSeek = await life.seek('90000');
    if (!retriedSeek.confirmed ||
        retriedSeek.targetMs != '90000' ||
        seekGen == client.generation) {
      throw StateError('Expected one reattach after stale client on seek');
    }

    // Live load replacement during a gated reconnect: in-flight generation seek
    // on load1 is retired and emits no event; Blood replaces load1 -> load2;
    // ShellLifecycle still holding load1 hits stale_load, reattaches to load2
    // and confirms on load2 with only a load2 event.
    emitted.clear();
    final load1 = LoadRef('6', '1');
    gate(true);
    final inFlightLoad1Seek = client.seek(load1, '95000');
    final retiredLoad1 = inFlightLoad1Seek.then(
      (_) => false,
      onError: (Object e) => e is BridgeRetiredException,
    );
    final replaceFuture = owner.replaceLoad();
    final reconnectDuringReplace = client.reconnect('6');
    gate(false);
    final newSerial = await replaceFuture;
    await reconnectDuringReplace;
    if (newSerial != '2' || !await retiredLoad1) {
      throw StateError('Expected live load replacement to 2 and retired seek');
    }
    if (emitted.isNotEmpty) {
      throw StateError('Leaked event from previous attachment: $emitted');
    }
    final afterReplace = await client.attach();
    if (afterReplace.active?.load.serial != '2' ||
        afterReplace.active?.positionMs != '95000') {
      throw StateError(
        'Unexpected post-replacement state: load=${afterReplace.active?.load} pos=${afterReplace.active?.positionMs}',
      );
    }
    // Direct stale load1 seek on the new attachment must be refused with stale_load.
    var staleLoadRefused = false;
    try {
      await client.seek(load1, '100000');
    } on BridgeRefusedException catch (error) {
      staleLoadRefused = error.refusal == 'stale_load';
    }
    if (!staleLoadRefused || emitted.isNotEmpty) {
      throw StateError('Expected stale_load refusal without events');
    }
    // ShellLifecycle still caches load1 from before the live replacement; its
    // seek must transparently recover via stale_load reattach onto load2.
    final recoveredSeek = await life.seek('105000');
    if (!recoveredSeek.confirmed ||
        recoveredSeek.load.serial != '2' ||
        recoveredSeek.targetMs != '105000') {
      throw StateError('ShellLifecycle did not recover onto load2');
    }
    if (emitted.length != 1) {
      throw StateError('Expected exactly one load2 event, got ${emitted.length}');
    }
    final eventLoad = emitted.single.change['load'] as Map<String, Object?>;
    if (eventLoad['serial'] != '2') {
      throw StateError('Expected load2 event, got $eventLoad');
    }

    // Queue ops & library.saved_page with stale_client auto-reattach recovery
    // and generation-fenced event stream delivery.
    final streamEvents = <BridgeEvent>[];
    final streamSub = client.events.listen(streamEvents.add);
    try {
      staleOpOnce = 'queue.list';
      final genBeforeList = client.generation;
      final q0 = await life.queueList();
      if (q0.entries.length != 1 ||
          q0.entries.single.trackId != '42' ||
          genBeforeList == client.generation) {
        throw StateError('queueList did not recover from stale_client');
      }

      staleOpOnce = 'queue.enqueue';
      final genBeforeEnq = client.generation;
      final enq = await life.enqueueTrack('43');
      if (enq.trackId != '43' ||
          enq.queueLen != '2' ||
          genBeforeEnq == client.generation) {
        throw StateError('enqueueTrack did not recover from stale_client');
      }
      final dup = await life.enqueueTrack('42');
      if (dup.trackId != '42' || dup.queueLen != '3') {
        throw StateError('enqueueTrack duplicate did not append');
      }

      staleOpOnce = 'queue.remove';
      final genBeforeRem = client.generation;
      final rem = await life.removeQueueEntry(dup.entry);
      if (!rem.changed ||
          rem.entry != dup.entry ||
          rem.queueLen != '2' ||
          genBeforeRem == client.generation) {
        throw StateError('removeQueueEntry did not recover from stale_client');
      }
      // Removing the already-removed entry propagates stale_load without swallowing.
      var staleEntryRefused = false;
      try {
        await life.removeQueueEntry(dup.entry);
      } on BridgeRefusedException catch (error) {
        staleEntryRefused = error.refusal == 'stale_load';
      }
      if (!staleEntryRefused) {
        throw StateError('Expected stale_load on second removeQueueEntry');
      }

      // library.saved_page with stale_client recovery + stale_revision propagation.
      await life.setSaved(true);
      staleOpOnce = 'library.saved_page';
      final genBeforePage = client.generation;
      final page = await life.savedPage(start: '0', limit: '10');
      if (page.total != '1' ||
          page.hasMore ||
          page.rows.single.item.id != '42' ||
          genBeforePage == client.generation) {
        throw StateError('savedPage did not recover from stale_client');
      }
      await life.setSaved(false);
      var staleRevisionRefused = false;
      try {
        await life.savedPage(start: '0', limit: '10', revision: page.revision);
      } on BridgeRefusedException catch (error) {
        staleRevisionRefused = error.refusal == 'stale_revision';
      }
      if (!staleRevisionRefused) {
        throw StateError('Expected stale_revision after save.set mutation');
      }

      // Verify enqueued/removed events flowed through client.events and push
      // events are generation-fenced.
      final activeGen = client.generation!;
      client.deliverPushEvent(
        '0',
        BridgeEvent(
          seq: '999',
          change: {
            'kind': 'removed',
            'entry': {'session': '6', 'serial': '99'},
            'queue_len': '1',
          },
        ),
      );
      client.deliverPushEvent(
        activeGen,
        BridgeEvent(
          seq: '1000',
          change: {
            'kind': 'enqueued',
            'entry': {'session': '6', 'serial': '99'},
            'track_id': '44',
            'queue_len': '3',
          },
        ),
      );
      await Future<void>.delayed(Duration.zero);
      final kinds = streamEvents.map((e) => e.change['kind']).toList();
      if (!kinds.contains('enqueued') || !kinds.contains('removed')) {
        throw StateError('Expected enqueued and removed events on stream: $kinds');
      }
      if (streamEvents.any((e) => e.seq == '999') ||
          !streamEvents.any((e) => e.seq == '1000')) {
        throw StateError('Push event generation fencing failed on stream');
      }
    } finally {
      await streamSub.cancel();
    }

    final last = life.setFavorite(true);
    final lastSeek = life.seek('120000');
    await life.dispose();
    if (!(await last).changed || !(await lastSeek).confirmed || client.isConnected)
      throw StateError('Lost write or seek on dispose');
  } finally {
    gate(false);
    await owner.close();
  }
  print(
    'PASS lifecycle: retired reply, write/seek before/during resume, stale retry, live load change, queue/saved_page, dispose',
  );
}
