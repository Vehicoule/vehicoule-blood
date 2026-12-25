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

      // Wave 6: queue.move, queue.mode, playlist.*, bookmark.*, and settings.*
      // through ShellLifecycle with stale_client auto-reattach recovery and
      // domain refusal propagation.
      final qBeforeMove = await life.queueList();
      staleOpOnce = 'queue.move';
      final genBeforeMove = client.generation;
      final movedQ = await life.moveQueueEntry(
        qBeforeMove.entries[1].entry,
        before: qBeforeMove.entries[0].entry,
      );
      if (!movedQ.changed ||
          movedQ.entry != qBeforeMove.entries[1].entry ||
          movedQ.before != qBeforeMove.entries[0].entry ||
          genBeforeMove == client.generation) {
        throw StateError('moveQueueEntry did not recover from stale_client');
      }
      // Move back to end; verify stale_load propagates on missing entry.
      final movedEnd = await life.moveQueueEntry(qBeforeMove.entries[1].entry);
      if (!movedEnd.changed || movedEnd.before != null) {
        throw StateError('moveQueueEntry to end failed');
      }
      var staleMoveRefused = false;
      try {
        await life.moveQueueEntry(LoadRef('6', '999'));
      } on BridgeRefusedException catch (error) {
        staleMoveRefused = error.refusal == 'stale_load';
      }
      if (!staleMoveRefused) {
        throw StateError('Expected stale_load on missing queue.move entry');
      }

      staleOpOnce = 'queue.mode';
      final genBeforeMode = client.generation;
      final modeRes = await life.setQueueMode(shuffle: true, repeat: 'all');
      if (!modeRes.changed ||
          modeRes.shuffle != true ||
          modeRes.repeat != 'all' ||
          genBeforeMode == client.generation) {
        throw StateError('setQueueMode did not recover from stale_client');
      }
      if ((await life.setQueueMode(repeat: 'all')).changed) {
        throw StateError('Expected no-op on identical queue.mode');
      }

      staleOpOnce = 'playlist.create';
      final genBeforeCreate = client.generation;
      final createdPl = await life.createPlaylist('  Road Trip  ');
      if (createdPl.name != 'Road Trip' ||
          genBeforeCreate == client.generation) {
        throw StateError('createPlaylist did not recover from stale_client');
      }
      var badPlNameRefused = false;
      try {
        await life.createPlaylist('   ');
      } on BridgeRefusedException catch (error) {
        badPlNameRefused = error.refusal == 'invalid_name';
      }
      if (!badPlNameRefused) {
        throw StateError('Expected invalid_name on blank playlist.create');
      }

      staleOpOnce = 'playlist.rename';
      final genBeforeRename = client.generation;
      final renamedPl = await life.renamePlaylist(
        playlist: createdPl.playlist,
        name: 'Highway',
        revision: createdPl.revision,
      );
      if (!renamedPl.changed ||
          renamedPl.name != 'Highway' ||
          genBeforeRename == client.generation) {
        throw StateError('renamePlaylist did not recover from stale_client');
      }
      var stalePlRevRefused = false;
      try {
        await life.renamePlaylist(
          playlist: createdPl.playlist,
          name: 'Other',
          revision: createdPl.revision,
        );
      } on BridgeRefusedException catch (error) {
        stalePlRevRefused = error.refusal == 'stale_revision';
      }
      if (!stalePlRevRefused) {
        throw StateError('Expected stale_revision on playlist.rename');
      }

      staleOpOnce = 'playlist.add';
      final genBeforeAdd = client.generation;
      final added1 = await life.addPlaylistTrack(
        playlist: createdPl.playlist,
        trackId: '42',
        revision: renamedPl.revision!,
      );
      if (added1.trackId != '42' || genBeforeAdd == client.generation) {
        throw StateError('addPlaylistTrack did not recover from stale_client');
      }
      final added2 = await life.addPlaylistTrack(
        playlist: createdPl.playlist,
        trackId: '43',
        revision: added1.revision,
      );

      staleOpOnce = 'playlist.move';
      final genBeforePlMove = client.generation;
      final plMoved = await life.movePlaylistEntry(
        playlist: createdPl.playlist,
        entry: added2.entry,
        before: added1.entry,
        revision: added2.revision,
      );
      if (!plMoved.changed || genBeforePlMove == client.generation) {
        throw StateError('movePlaylistEntry did not recover from stale_client');
      }

      staleOpOnce = 'playlist.page';
      final genBeforePlPage = client.generation;
      final plPage = await life.playlistPage(
        playlist: createdPl.playlist,
        revision: plMoved.revision!,
        start: '0',
        limit: '1',
      );
      if (plPage.total != '2' ||
          !plPage.hasMore ||
          plPage.rows.single.trackId != '43' ||
          genBeforePlPage == client.generation) {
        throw StateError('playlistPage did not recover from stale_client');
      }

      staleOpOnce = 'playlist.remove';
      final genBeforePlRem = client.generation;
      final plRemoved = await life.removePlaylistEntry(
        playlist: createdPl.playlist,
        entry: added2.entry,
        revision: plMoved.revision!,
      );
      if (plRemoved.entry != added2.entry ||
          genBeforePlRem == client.generation) {
        throw StateError(
          'removePlaylistEntry did not recover from stale_client',
        );
      }
      var missingOccRefused = false;
      try {
        await life.removePlaylistEntry(
          playlist: createdPl.playlist,
          entry: added2.entry,
          revision: plRemoved.revision,
        );
      } on BridgeRefusedException catch (error) {
        missingOccRefused = error.refusal == 'missing_occurrence';
      }
      if (!missingOccRefused) {
        throw StateError('Expected missing_occurrence on second playlist.remove');
      }

      staleOpOnce = 'playlist.list';
      final genBeforePlList = client.generation;
      final plList = await life.playlistList();
      if (plList.playlists.length != 1 ||
          plList.playlists.single.name != 'Highway' ||
          plList.playlists.single.count != '1' ||
          genBeforePlList == client.generation) {
        throw StateError('playlistList did not recover from stale_client');
      }

      staleOpOnce = 'bookmark.add';
      final genBeforeBmAdd = client.generation;
      final bm1 = await life.addBookmark(
        id: '10',
        name: '  Opening  ',
        edition: '100',
        section: '1',
        offset: '25',
      );
      if (bm1.name != 'Opening' || genBeforeBmAdd == client.generation) {
        throw StateError('addBookmark did not recover from stale_client');
      }
      await life.addBookmark(
        id: '11',
        name: 'Page 7',
        edition: '200',
        page: '7',
      );
      staleOpOnce = 'bookmark.list';
      final genBeforeBmList = client.generation;
      final bmFiltered = await life.bookmarkList(edition: '200');
      if (bmFiltered.bookmarks.length != 1 ||
          bmFiltered.bookmarks.single.page != '7' ||
          genBeforeBmList == client.generation) {
        throw StateError('bookmarkList did not recover from stale_client');
      }
      staleOpOnce = 'bookmark.remove';
      final genBeforeBmRem = client.generation;
      final bmRem = await life.removeBookmark('10');
      if (!bmRem.changed ||
          bmRem.id != '10' ||
          genBeforeBmRem == client.generation) {
        throw StateError('removeBookmark did not recover from stale_client');
      }

      staleOpOnce = 'settings.get';
      final genBeforeSetGet = client.generation;
      final defaultSettings = await life.getSettings();
      if (defaultSettings.language != 'en' ||
          defaultSettings.theme != 'system' ||
          defaultSettings.region != 'world' ||
          genBeforeSetGet == client.generation) {
        throw StateError('getSettings did not recover from stale_client');
      }
      staleOpOnce = 'settings.set';
      final genBeforeSetSet = client.generation;
      final updatedSettings = await life.setSettings(
        language: 'fr',
        theme: 'graphite',
        region: 'FR',
        providerId: '2',
        disabled: true,
      );
      if (!updatedSettings.changed ||
          updatedSettings.settings?.language != 'fr' ||
          updatedSettings.settings?.theme != 'graphite' ||
          updatedSettings.settings?.region != 'FR' ||
          !(updatedSettings.settings?.disabledProviders.contains('2') ??
              false) ||
          genBeforeSetSet == client.generation) {
        throw StateError('setSettings did not recover from stale_client');
      }
      var invalidSettingRefused = false;
      try {
        await life.setSettings(region: 'xx');
      } on BridgeRefusedException catch (error) {
        invalidSettingRefused = error.refusal == 'invalid_setting';
      }
      if (!invalidSettingRefused) {
        throw StateError('Expected invalid_setting on bad settings.set');
      }

      // Verify Wave 5 & Wave 6 events flowed through client.events and push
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
      final kinds = streamEvents.map((e) => e.change['kind']).toSet();
      for (final expectedKind in const [
        'enqueued',
        'removed',
        'queue_moved',
        'queue_mode',
        'playlist_created',
        'playlist_renamed',
        'playlist_added',
        'playlist_moved',
        'playlist_removed',
        'bookmark_added',
        'bookmark_removed',
        'settings',
      ]) {
        if (!kinds.contains(expectedKind)) {
          throw StateError(
            'Expected $expectedKind event on stream: $kinds',
          );
        }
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
    'PASS lifecycle: retired reply, write/seek before/during resume, stale retry, live load change, queue/saved_page/playlists/bookmarks/settings, dispose',
  );
}
