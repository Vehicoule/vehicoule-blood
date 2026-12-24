import 'dart:ffi';
import 'dart:io';

import 'client.dart';
import 'owner.dart';
import 'lifecycle.dart';
import 'shell_path.dart';

Future<void> main(List<String> args) async {
  final lib = DynamicLibrary.open(args.single);
  final dir = Directory.systemTemp.createTempSync('véhicoule-');
  try {
    final path = selectShellPath(dir.path, 'probe');
    final db = File(path);
    for (final id in [6, 7, 8]) {
      final owner = WireOwner(lib, id, checkpoint: path);
      final life = ShellLifecycle(
        BridgeClient(owner.exchange),
        '$id',
        ItemRef('track', '42'),
      );
      try {
        final state = await life.resume();
        if (state.favorite != (id == 7))
          throw StateError('Wrong restored favorite $id');
        final expectedPos = id == 6 ? '0' : (id == 7 ? '90000' : '45000');
        if (state.active?.positionMs != expectedPos) {
          throw StateError(
            'Wrong restored position $id: ${state.active?.positionMs} != $expectedPos',
          );
        }
        if (id != 8) {
          await life.setFavorite(id == 6);
          final sought = await life.seek(id == 6 ? '90000' : '45000');
          if (!sought.confirmed) throw StateError('Unconfirmed seek $id');
          if (!db.existsSync()) throw StateError('Uncommitted response');
        } else {
          db.writeAsStringSync('damaged');
          try {
            await life.setFavorite(true);
            throw StateError('Accepted failed save');
          } on BridgeTransportException {
            if ((await life.resume()).favorite)
              throw StateError('Failed write was not rolled back');
          }
          try {
            await life.seek('120000');
            throw StateError('Accepted failed seek save');
          } on BridgeTransportException {
            final recovered = await life.resume();
            if (recovered.active?.positionMs != '45000') {
              throw StateError(
                'Failed seek was not rolled back: ${recovered.active?.positionMs}',
              );
            }
          }
        }
      } finally {
        await life.dispose();
        await owner.close();
      }
    }
    try {
      final unexpected = WireOwner(lib, 9, checkpoint: path);
      await unexpected.close();
      throw Exception('Opened corrupt checkpoint');
    } on StateError catch (e) {
      if (!e.toString().contains('start owner (4)')) rethrow;
    }
    if (db.readAsStringSync() != 'damaged')
      throw StateError('Overwrote damaged file');

    // D30: save, favorite and seek survive a restart; unsaving while playing
    // keeps the favorite, the active load and the position, and a later cold
    // restart still restores the unsaved state.
    final d30Path = selectShellPath(dir.path, 'probe-d30');
    final d30 = File(d30Path);
    final first = WireOwner(lib, 21, checkpoint: d30Path);
    try {
      if (await first.setSaved(true) != 0) {
        throw StateError('setSaved(true) failed');
      }
      final life = ShellLifecycle(
        BridgeClient(first.exchange),
        '21',
        ItemRef('track', '42'),
      );
      try {
        final state = await life.resume();
        if (state.favorite || state.active?.positionMs != '0') {
          throw StateError('Unexpected initial D30 state');
        }
        await life.setFavorite(true);
        final sought = await life.seek('90000');
        if (!sought.confirmed) throw StateError('Unconfirmed D30 seek');
        if ((await first.deviceCheck(2, false))['saved'] != true) {
          throw StateError('Save did not apply');
        }
      } finally {
        await life.dispose();
      }
    } finally {
      await first.close();
    }
    final second = WireOwner(lib, 22, checkpoint: d30Path);
    try {
      final life = ShellLifecycle(
        BridgeClient(second.exchange),
        '22',
        ItemRef('track', '42'),
      );
      try {
        final restored = await life.resume();
        if (!restored.favorite) throw StateError('Lost favorite after restart');
        if (restored.active?.positionMs != '90000') {
          throw StateError(
            'Lost position after restart: ${restored.active?.positionMs}',
          );
        }
        if ((await second.deviceCheck(2, false))['saved'] != true) {
          throw StateError('Lost save after restart');
        }
        // Unsave while playing: favorite, active load and position stay intact.
        final load = restored.active!.load;
        if (await second.setSaved(false) != 0) {
          throw StateError('setSaved(false) while playing failed');
        }
        if ((await second.deviceCheck(2, false))['saved'] != false) {
          throw StateError('Unsave did not apply');
        }
        final after = await life.resume();
        if (!after.favorite) throw StateError('Unsave cleared the favorite');
        if (after.active?.load != load) {
          throw StateError('Unsave replaced the active load');
        }
        if (after.active?.positionMs != '90000') {
          throw StateError(
            'Unsave moved the position: ${after.active?.positionMs}',
          );
        }
      } finally {
        await life.dispose();
      }
    } finally {
      await second.close();
    }
    final third = WireOwner(lib, 23, checkpoint: d30Path);
    try {
      final life = ShellLifecycle(
        BridgeClient(third.exchange),
        '23',
        ItemRef('track', '42'),
      );
      try {
        final restored = await life.resume();
        if (!restored.favorite) {
          throw StateError('Cold restart lost the favorite');
        }
        if (restored.active?.positionMs != '90000') {
          throw StateError(
            'Cold restart lost the position: ${restored.active?.positionMs}',
          );
        }
        if ((await third.deviceCheck(2, false))['saved'] != false) {
          throw StateError('Cold restart resurrected the save');
        }
        // A damaged checkpoint refuses the save and rolls the library back.
        d30.writeAsStringSync('damaged');
        if (await third.setSaved(true) != -4) {
          throw StateError('Damaged checkpoint accepted a save');
        }
        if ((await third.deviceCheck(2, false))['saved'] != false) {
          throw StateError('Failed save was not rolled back');
        }
        if (!(await life.resume()).favorite) {
          throw StateError('Failed save disturbed the favorite');
        }
      } finally {
        await life.dispose();
      }
    } finally {
      await third.close();
    }
    try {
      final unexpected = WireOwner(lib, 24, checkpoint: d30Path);
      await unexpected.close();
      throw Exception('Opened corrupt D30 checkpoint');
    } on StateError catch (e) {
      if (!e.toString().contains('start owner (4)')) rethrow;
    }
    if (d30.readAsStringSync() != 'damaged') {
      throw StateError('Overwrote damaged D30 file');
    }

    // M6: API v1 save.set and queue skips persist across cold SQLite v5
    // restarts and roll back on a damaged checkpoint. The fixture queue holds
    // three entries (42, 43, 42 duplicate) so playback.next/previous walk real
    // duplicate-occurrence transitions, each on a fresh load serial.
    final m6Path = selectShellPath(dir.path, 'probe-m6');
    final m6 = File(m6Path);
    final m6First = WireOwner(lib, 41, checkpoint: m6Path);
    try {
      final life = ShellLifecycle(
        BridgeClient(m6First.exchange),
        '41',
        ItemRef('track', '42'),
      );
      try {
        final state = await life.resume();
        if (state.favorite || state.active?.positionMs != '0') {
          throw StateError('Unexpected initial M6 state');
        }
        if (state.playing?.id != '42') {
          throw StateError('Fresh M6 queue did not start on track 42');
        }
        // API v1 save.set(true)/(false) through dispatch_wire persist.
        final saved = await life.setSaved(true);
        if (!saved.changed || saved.saved != true) {
          throw StateError('API v1 save.set(true) did not apply');
        }
        if ((await m6First.deviceCheck(2, false))['saved'] != true) {
          throw StateError('API v1 save did not apply');
        }
        final unsaved = await life.setSaved(false);
        if (!unsaved.changed || unsaved.saved != false) {
          throw StateError('API v1 save.set(false) did not apply');
        }
        if ((await m6First.deviceCheck(2, false))['saved'] != false) {
          throw StateError('API v1 unsave did not apply');
        }
        await life.setSaved(true);
        // Queue skips: 42 -> 43 -> 42 (duplicate) -> 43, fresh load serials.
        final next1 = await life.next();
        if (!next1.changed ||
            next1.playing?.id != '43' ||
            next1.active?.load.serial != '2' ||
            next1.active?.positionMs != '0') {
          throw StateError('playback.next did not advance to track 43: $next1');
        }
        final next2 = await life.next();
        if (!next2.changed ||
            next2.playing?.id != '42' ||
            next2.active?.load.serial != '3') {
          throw StateError(
            'playback.next did not advance to the duplicate: $next2',
          );
        }
        final prev1 = await life.previous();
        if (!prev1.changed ||
            prev1.playing?.id != '43' ||
            prev1.active?.load.serial != '4') {
          throw StateError('playback.previous did not return to track 43: $prev1');
        }
        final sought = await life.seek('45000');
        if (!sought.confirmed ||
            sought.targetMs != '45000' ||
            sought.load.serial != '4') {
          throw StateError('M6 seek did not confirm on load 4');
        }
      } finally {
        await life.dispose();
      }
    } finally {
      await m6First.close();
    }
    // Cold restart: the API v1 save and the track 43 selection at 45000 ms
    // both survived; an API v1 unsave then persists too.
    final m6Second = WireOwner(lib, 42, checkpoint: m6Path);
    try {
      if ((await m6Second.deviceCheck(2, false))['saved'] != true) {
        throw StateError('API v1 save did not persist across restart');
      }
      final client = BridgeClient(m6Second.exchange);
      try {
        await client.connect('42');
        final restored = await client.attach();
        if (restored.playing?.id != '43') {
          throw StateError('Cold restart did not restore track 43');
        }
        if (restored.active?.positionMs != '45000') {
          throw StateError(
            'Cold restart lost the sought position: ${restored.active?.positionMs}',
          );
        }
        final unsaved = await client.setSaved(ItemRef('track', '42'), false);
        if (!unsaved.changed || unsaved.saved != false) {
          throw StateError('API v1 unsave after restart did not apply');
        }
      } finally {
        await client.close();
        client.detach();
      }
    } finally {
      await m6Second.close();
    }
    // Second cold restart: the unsave persisted. A damaged checkpoint then
    // refuses API v1 save.set and queue skips and rolls both back.
    final m6Third = WireOwner(lib, 43, checkpoint: m6Path);
    try {
      if ((await m6Third.deviceCheck(2, false))['saved'] != false) {
        throw StateError('API v1 unsave did not persist across restart');
      }
      final client = BridgeClient(m6Third.exchange);
      try {
        await client.connect('43');
        final restored = await client.attach();
        if (restored.playing?.id != '43' ||
            restored.active?.positionMs != '45000') {
          throw StateError('Second restart lost the track 43 selection');
        }
        m6.writeAsStringSync('damaged');
        try {
          await client.setSaved(ItemRef('track', '42'), true);
          throw StateError('Damaged checkpoint accepted an API v1 save');
        } on BridgeTransportException {
          if ((await m6Third.deviceCheck(2, false))['saved'] != false) {
            throw StateError('Failed API v1 save was not rolled back');
          }
        }
        try {
          await client.previous(restored.active!.load);
          throw StateError('Damaged checkpoint accepted a queue skip');
        } on BridgeTransportException {
          final rolledBack = await client.attach();
          if (rolledBack.playing?.id != '43' ||
              rolledBack.active?.positionMs != '45000') {
            throw StateError('Failed queue skip was not rolled back');
          }
        }
      } finally {
        await client.close();
        client.detach();
      }
    } finally {
      await m6Third.close();
    }
    try {
      final unexpected = WireOwner(lib, 44, checkpoint: m6Path);
      await unexpected.close();
      throw Exception('Opened corrupt M6 checkpoint');
    } on StateError catch (e) {
      if (!e.toString().contains('start owner (4)')) rethrow;
    }
    if (m6.readAsStringSync() != 'damaged') {
      throw StateError('Overwrote damaged M6 file');
    }

    // M6 Wave 5: API v1 queue.list, queue.enqueue, queue.remove, and paginated
    // library.saved_page persist across cold SQLite v5 restarts and roll back
    // cleanly on a damaged checkpoint.
    final w5Path = selectShellPath(dir.path, 'probe-m6-w5');
    final w5 = File(w5Path);
    final w5First = WireOwner(lib, 51, checkpoint: w5Path);
    try {
      final life = ShellLifecycle(
        BridgeClient(w5First.exchange),
        '51',
        ItemRef('track', '42'),
      );
      try {
        await life.resume();
        final initial = await life.queueList();
        if (initial.entries.map((e) => e.trackId).toList().join(',') !=
            '42,43,42') {
          throw StateError('Unexpected initial W5 queue: ${initial.entries}');
        }
        final enq44 = await life.enqueueTrack('44');
        if (enq44.trackId != '44' || enq44.entry.serial != '4') {
          throw StateError('Unexpected enqueue(44): $enq44');
        }
        final enqDup = await life.enqueueTrack('42');
        if (enqDup.trackId != '42' || enqDup.entry.serial != '5') {
          throw StateError('Unexpected duplicate enqueue(42): $enqDup');
        }
        await life.setSaved(true);
        await life.setFavorite(true);
        // Save tracks 43 and 44 via client so saved_page has 3 rows to paginate.
        await life.client.setSaved(ItemRef('track', '43'), true);
        await life.client.setSaved(ItemRef('track', '44'), true);
        final page0 = await life.savedPage(start: '0', limit: '2');
        if (page0.total != '3' ||
            !page0.hasMore ||
            page0.rows.length != 2 ||
            page0.rows[0].item.id != '42' ||
            !page0.rows[0].favorite ||
            page0.rows[1].item.id != '43' ||
            page0.rows[1].favorite) {
          throw StateError('Unexpected W5 saved_page page 0: $page0');
        }
        final page1 = await life.savedPage(
          start: '2',
          limit: '2',
          revision: page0.revision,
        );
        if (page1.total != '3' ||
            page1.hasMore ||
            page1.rows.length != 1 ||
            page1.rows[0].item.id != '44') {
          throw StateError('Unexpected W5 saved_page page 1: $page1');
        }
      } finally {
        await life.dispose();
      }
    } finally {
      await w5First.close();
    }

    // Cold restart 1: 5-entry queue and 3 saved rows survive; remove the middle
    // duplicate occurrence while keeping the active playback & other duplicates.
    final w5Second = WireOwner(lib, 52, checkpoint: w5Path);
    try {
      final life = ShellLifecycle(
        BridgeClient(w5Second.exchange),
        '52',
        ItemRef('track', '42'),
      );
      try {
        final attached = await life.resume();
        if (attached.playing?.id != '42') {
          throw StateError('W5 restart 1 lost active track 42');
        }
        final q = await life.queueList();
        if (q.entries.map((e) => e.trackId).toList().join(',') !=
            '42,43,42,44,42') {
          throw StateError('W5 restart 1 queue mismatch: ${q.entries}');
        }
        final removed = await life.removeQueueEntry(q.entries[2].entry);
        if (removed.entry != q.entries[2].entry) {
          throw StateError('W5 removeQueueEntry mismatch: $removed');
        }
        final afterRemove = await life.queueList();
        if (afterRemove.entries.map((e) => e.trackId).toList().join(',') !=
                '42,43,44,42' ||
            afterRemove.active?.load != attached.active?.load) {
          throw StateError('W5 queue after remove mismatch: $afterRemove');
        }
        final page = await life.savedPage(start: '0', limit: '2');
        if (page.total != '3' || !page.hasMore || !page.rows[0].favorite) {
          throw StateError('W5 restart 1 saved_page mismatch: $page');
        }
        // Mutating saved library invalidates the pinned revision.
        await life.client.setSaved(ItemRef('track', '44'), false);
        try {
          await life.savedPage(start: '0', limit: '2', revision: page.revision);
          throw StateError('Accepted stale_revision on saved_page');
        } on BridgeRefusedException catch (error) {
          if (error.refusal != 'stale_revision') rethrow;
        }
      } finally {
        await life.dispose();
      }
    } finally {
      await w5Second.close();
    }

    // Cold restart 2: 4-entry queue and 2 saved rows survive; damaged checkpoint
    // refuses queue.enqueue and queue.remove and rolls both back.
    final w5Third = WireOwner(lib, 53, checkpoint: w5Path);
    try {
      final life = ShellLifecycle(
        BridgeClient(w5Third.exchange),
        '53',
        ItemRef('track', '42'),
      );
      try {
        await life.resume();
        final q = await life.queueList();
        if (q.entries.map((e) => e.trackId).toList().join(',') !=
            '42,43,44,42') {
          throw StateError('W5 restart 2 queue mismatch: ${q.entries}');
        }
        final page = await life.savedPage(start: '0', limit: '5');
        if (page.total != '2' ||
            page.hasMore ||
            page.rows.map((r) => r.item.id).join(',') != '42,43') {
          throw StateError('W5 restart 2 saved_page mismatch: $page');
        }
        w5.writeAsStringSync('damaged');
        try {
          await life.enqueueTrack('45');
          throw StateError('Damaged checkpoint accepted queue.enqueue');
        } on BridgeTransportException {
          final rolled = await life.queueList();
          if (rolled.entries.map((e) => e.trackId).toList().join(',') !=
              '42,43,44,42') {
            throw StateError('Failed enqueue was not rolled back: $rolled');
          }
        }
        try {
          await life.removeQueueEntry(q.entries[1].entry);
          throw StateError('Damaged checkpoint accepted queue.remove');
        } on BridgeTransportException {
          final rolled = await life.queueList();
          if (rolled.entries.map((e) => e.trackId).toList().join(',') !=
              '42,43,44,42') {
            throw StateError('Failed remove was not rolled back: $rolled');
          }
        }
        try {
          await life.removeQueueEntry(q.entries[0].entry);
          throw StateError('Damaged checkpoint accepted selected queue.remove');
        } on BridgeTransportException {
          final rolled = await life.queueList();
          final resumed = await life.resume();
          if (rolled.entries.map((e) => e.trackId).toList().join(',') !=
                  '42,43,44,42' ||
              resumed.playing?.id != '42') {
            throw StateError(
              'Failed selected remove was not rolled back: $rolled playing=${resumed.playing}',
            );
          }
        }
      } finally {
        await life.dispose();
      }
    } finally {
      await w5Third.close();
    }
    try {
      final unexpected = WireOwner(lib, 54, checkpoint: w5Path);
      await unexpected.close();
      throw Exception('Opened corrupt M6 W5 checkpoint');
    } on StateError catch (e) {
      if (!e.toString().contains('start owner (4)')) rethrow;
    }
    if (w5.readAsStringSync() != 'damaged') {
      throw StateError('Overwrote damaged M6 W5 file');
    }

    // M6 Wave 6: API v1 queue.move, queue.mode, playlist.*, and bookmark.*
    // persist across cold SQLite v5 restarts and roll back cleanly on a
    // damaged checkpoint.
    final w6Path = selectShellPath(dir.path, 'probe-m6-w6');
    final w6 = File(w6Path);
    final w6First = WireOwner(lib, 61, checkpoint: w6Path);
    try {
      final life = ShellLifecycle(
        BridgeClient(w6First.exchange),
        '61',
        ItemRef('track', '42'),
      );
      try {
        await life.resume();
        final q0 = await life.queueList();
        if (q0.entries.map((e) => e.trackId).join(',') != '42,43,42') {
          throw StateError('Unexpected initial W6 queue: ${q0.entries}');
        }
        final movedQ = await life.moveQueueEntry(
          q0.entries[1].entry,
          before: q0.entries[0].entry,
        );
        if (!movedQ.changed) {
          throw StateError('W6 queue.move did not apply');
        }
        final mode1 = await life.setQueueMode(repeat: 'all');
        if (!mode1.changed || mode1.shuffle != false || mode1.repeat != 'all') {
          throw StateError('W6 queue.mode did not apply: $mode1');
        }
        final createdPl = await life.createPlaylist('  Road  ');
        final renamedPl = await life.renamePlaylist(
          playlist: createdPl.playlist,
          name: 'Tour',
          revision: createdPl.revision,
        );
        final added1 = await life.addPlaylistTrack(
          playlist: createdPl.playlist,
          trackId: '42',
          revision: renamedPl.revision!,
        );
        final added2 = await life.addPlaylistTrack(
          playlist: createdPl.playlist,
          trackId: '43',
          revision: added1.revision,
        );
        final movedPl = await life.movePlaylistEntry(
          playlist: createdPl.playlist,
          entry: added2.entry,
          before: added1.entry,
          revision: added2.revision,
        );
        if (!movedPl.changed) {
          throw StateError('W6 playlist.move did not apply');
        }
        await life.addBookmark(
          id: '1',
          name: 'Passage One',
          edition: '10',
          section: '2',
          offset: '50',
        );
        await life.addBookmark(
          id: '2',
          name: 'Page Nine',
          edition: '20',
          page: '9',
        );
      } finally {
        await life.dispose();
      }
    } finally {
      await w6First.close();
    }

    // Cold restart 1: verify queue order, queue mode, playlist, and bookmarks
    // all survived; mutate each (including enabling shuffle) and persist again.
    late String expectedQueueAfterRestart2;
    final w6Second = WireOwner(lib, 62, checkpoint: w6Path);
    try {
      final life = ShellLifecycle(
        BridgeClient(w6Second.exchange),
        '62',
        ItemRef('track', '42'),
      );
      try {
        await life.resume();
        final q = await life.queueList();
        if (q.entries.map((e) => e.trackId).join(',') != '43,42,42') {
          throw StateError('W6 restart 1 lost queue order: ${q.entries}');
        }
        if ((await life.setQueueMode(shuffle: false, repeat: 'all')).changed) {
          throw StateError('W6 restart 1 lost repeat mode');
        }
        final mode2 = await life.setQueueMode(shuffle: true, repeat: 'one');
        if (!mode2.changed || mode2.shuffle != true || mode2.repeat != 'one') {
          throw StateError('W6 restart 1 queue.mode update failed');
        }
        expectedQueueAfterRestart2 = (await life.queueList()).entries
            .map((e) => e.trackId)
            .join(',');
        final pls = await life.playlistList();
        if (pls.playlists.length != 1 ||
            pls.playlists.single.name != 'Tour' ||
            pls.playlists.single.count != '2') {
          throw StateError('W6 restart 1 lost playlist: ${pls.playlists}');
        }
        final pl = pls.playlists.single;
        final page = await life.playlistPage(
          playlist: pl.id,
          revision: pl.revision,
          start: '0',
          limit: '5',
        );
        if (page.rows.map((r) => r.trackId).join(',') != '43,42') {
          throw StateError('W6 restart 1 lost playlist track order: $page');
        }
        await life.removePlaylistEntry(
          playlist: pl.id,
          entry: page.rows.first.entry,
          revision: pl.revision,
        );
        final bms = await life.bookmarkList();
        if (bms.bookmarks.length != 2 ||
            !bms.bookmarks[0].isPassage ||
            !bms.bookmarks[1].isPage) {
          throw StateError('W6 restart 1 lost bookmarks: ${bms.bookmarks}');
        }
        final filtered = await life.bookmarkList(edition: '20');
        if (filtered.bookmarks.length != 1 ||
            filtered.bookmarks.single.id != '2') {
          throw StateError('W6 restart 1 bookmark filter mismatch');
        }
        final removedBm = await life.removeBookmark('1');
        if (!removedBm.changed || removedBm.id != '1') {
          throw StateError('W6 restart 1 bookmark.remove failed');
        }
      } finally {
        await life.dispose();
      }
    } finally {
      await w6Second.close();
    }

    // Cold restart 2: verify edits survived; damage DB and verify every Wave 6
    // mutating op rolls back cleanly on BridgeTransportException.
    final w6Third = WireOwner(lib, 63, checkpoint: w6Path);
    try {
      final life = ShellLifecycle(
        BridgeClient(w6Third.exchange),
        '63',
        ItemRef('track', '42'),
      );
      try {
        await life.resume();
        if ((await life.setQueueMode(shuffle: true, repeat: 'one')).changed) {
          throw StateError('W6 restart 2 lost updated queue mode');
        }
        final q = await life.queueList();
        if (q.entries.map((e) => e.trackId).join(',') !=
            expectedQueueAfterRestart2) {
          throw StateError('W6 restart 2 queue mismatch: ${q.entries}');
        }
        final pl = (await life.playlistList()).playlists.single;
        if (pl.name != 'Tour' || pl.count != '1') {
          throw StateError('W6 restart 2 playlist mismatch: $pl');
        }
        final plPage = await life.playlistPage(
          playlist: pl.id,
          revision: pl.revision,
          start: '0',
          limit: '5',
        );
        if (plPage.rows.single.trackId != '42') {
          throw StateError('W6 restart 2 playlist rows mismatch: $plPage');
        }
        final bms = await life.bookmarkList();
        if (bms.bookmarks.length != 1 || bms.bookmarks.single.id != '2') {
          throw StateError('W6 restart 2 bookmarks mismatch: ${bms.bookmarks}');
        }

        w6.writeAsStringSync('damaged');
        try {
          await life.moveQueueEntry(q.entries[0].entry);
          throw StateError('Damaged checkpoint accepted queue.move');
        } on BridgeTransportException {
          final rolled = await life.queueList();
          if (rolled.entries.map((e) => e.trackId).join(',') !=
              expectedQueueAfterRestart2) {
            throw StateError('Failed queue.move was not rolled back');
          }
        }
        try {
          await life.setQueueMode(repeat: 'off');
          throw StateError('Damaged checkpoint accepted queue.mode');
        } on BridgeTransportException {
          if ((await life.setQueueMode(shuffle: true, repeat: 'one')).changed) {
            throw StateError('Failed queue.mode was not rolled back');
          }
        }
        try {
          await life.createPlaylist('Should Roll Back');
          throw StateError('Damaged checkpoint accepted playlist.create');
        } on BridgeTransportException {
          if ((await life.playlistList()).playlists.length != 1) {
            throw StateError('Failed playlist.create was not rolled back');
          }
        }
        try {
          await life.renamePlaylist(
            playlist: pl.id,
            name: 'Broken',
            revision: pl.revision,
          );
          throw StateError('Damaged checkpoint accepted playlist.rename');
        } on BridgeTransportException {
          if ((await life.playlistList()).playlists.single.name != 'Tour') {
            throw StateError('Failed playlist.rename was not rolled back');
          }
        }
        try {
          await life.addPlaylistTrack(
            playlist: pl.id,
            trackId: '44',
            revision: pl.revision,
          );
          throw StateError('Damaged checkpoint accepted playlist.add');
        } on BridgeTransportException {
          if ((await life.playlistList()).playlists.single.count != '1') {
            throw StateError('Failed playlist.add was not rolled back');
          }
        }
        try {
          await life.removePlaylistEntry(
            playlist: pl.id,
            entry: plPage.rows.single.entry,
            revision: pl.revision,
          );
          throw StateError('Damaged checkpoint accepted playlist.remove');
        } on BridgeTransportException {
          if ((await life.playlistList()).playlists.single.count != '1') {
            throw StateError('Failed playlist.remove was not rolled back');
          }
        }
        try {
          await life.addBookmark(
            id: '3',
            name: 'Broken',
            edition: '30',
            page: '1',
          );
          throw StateError('Damaged checkpoint accepted bookmark.add');
        } on BridgeTransportException {
          if ((await life.bookmarkList()).bookmarks.length != 1) {
            throw StateError('Failed bookmark.add was not rolled back');
          }
        }
        try {
          await life.removeBookmark('2');
          throw StateError('Damaged checkpoint accepted bookmark.remove');
        } on BridgeTransportException {
          if ((await life.bookmarkList()).bookmarks.single.id != '2') {
            throw StateError('Failed bookmark.remove was not rolled back');
          }
        }
      } finally {
        await life.dispose();
      }
    } finally {
      await w6Third.close();
    }
    try {
      final unexpected = WireOwner(lib, 64, checkpoint: w6Path);
      await unexpected.close();
      throw Exception('Opened corrupt M6 W6 checkpoint');
    } on StateError catch (e) {
      if (!e.toString().contains('start owner (4)')) rethrow;
    }
    if (w6.readAsStringSync() != 'damaged') {
      throw StateError('Overwrote damaged M6 W6 file');
    }

    // Production cleanApp entry point (vca_app_start -> vc_app_open):
    // starts empty and paused, persists mutations, and restores cleanly paused
    // on cold restart without fixture tracks or auto-play.
    final appPath = selectShellPath(dir.path, 'probe-clean-app');
    final appFile = File(appPath);
    final appFirst = WireOwner(lib, 71, checkpoint: appPath, cleanApp: true);
    try {
      final client = BridgeClient(appFirst.exchange);
      try {
        await client.connect('71');
        final initial = await client.attach();
        if (initial.active != null || initial.playing != null) {
          throw StateError(
            'cleanApp fresh launch was not paused: active=${initial.active} playing=${initial.playing}',
          );
        }
        final q0 = await client.queueList();
        if (q0.entries.isNotEmpty) {
          throw StateError('cleanApp fresh launch had non-empty queue: ${q0.entries}');
        }
        final saved0 = await client.savedPage(start: '0', limit: '10');
        if (saved0.total != '0' || saved0.rows.isNotEmpty) {
          throw StateError('cleanApp fresh launch had non-empty library: $saved0');
        }
        final enq1 = await client.enqueueTrack('101');
        final enq2 = await client.enqueueTrack('102');
        final played = await client.play(enq1.entry);
        if (!played.changed ||
            played.playing?.id != '101' ||
            played.active == null) {
          throw StateError('cleanApp playback.play failed: $played');
        }
        final saved = await client.setSaved(ItemRef('track', '101'), true);
        if (!saved.changed || saved.saved != true) {
          throw StateError('cleanApp save.set failed: $saved');
        }
        final fav = await client.setFavorite(ItemRef('track', '101'), true);
        if (!fav.changed || fav.item?.id != '101') {
          throw StateError('cleanApp favorite.set failed: $fav');
        }
        final st = await client.setSettings(
          language: 'fr',
          theme: 'graphite',
          region: 'FR',
          providerId: '2',
          disabled: true,
        );
        if (!st.changed || st.settings?.region != 'FR') {
          throw StateError('cleanApp settings.set failed: $st');
        }
        if (enq2.trackId != '102' || !appFile.existsSync()) {
          throw StateError('cleanApp mutations did not persist');
        }
      } finally {
        await client.close();
        client.detach();
      }
    } finally {
      await appFirst.close();
    }

    // Cold restart with cleanApp: true restores queue, library, favorites and
    // settings while keeping playback cleanly paused (active == null).
    final appSecond = WireOwner(lib, 72, checkpoint: appPath, cleanApp: true);
    try {
      final client = BridgeClient(appSecond.exchange);
      try {
        await client.connect('72');
        final restored = await client.attach();
        if (restored.active != null || restored.playing != null) {
          throw StateError(
            'cleanApp cold restart auto-played: active=${restored.active} playing=${restored.playing}',
          );
        }
        final q = await client.queueList();
        if (q.entries.map((e) => e.trackId).join(',') != '101,102') {
          throw StateError('cleanApp restart queue mismatch: ${q.entries}');
        }
        final page = await client.savedPage(start: '0', limit: '10');
        if (page.total != '1' ||
            page.rows.single.item.id != '101' ||
            !page.rows.single.favorite) {
          throw StateError('cleanApp restart saved_page mismatch: $page');
        }
        final settings = await client.getSettings();
        if (settings.language != 'fr' ||
            settings.theme != 'graphite' ||
            settings.region != 'FR' ||
            settings.disabledProviders.join(',') != '2') {
          throw StateError('cleanApp restart settings mismatch: $settings');
        }
        final resumedPlay = await client.play(q.entries.first.entry);
        if (!resumedPlay.changed ||
            resumedPlay.playing?.id != '101' ||
            resumedPlay.active == null) {
          throw StateError('cleanApp explicit play after restart failed: $resumedPlay');
        }
      } finally {
        await client.close();
        client.detach();
      }
    } finally {
      await appSecond.close();
    }

    appFile.writeAsStringSync('damaged');
    try {
      final unexpected = WireOwner(lib, 73, checkpoint: appPath, cleanApp: true);
      await unexpected.close();
      throw Exception('Opened corrupt cleanApp checkpoint');
    } on StateError catch (e) {
      if (!e.toString().contains('start owner (4)')) rethrow;
    }
    if (appFile.readAsStringSync() != 'damaged') {
      throw StateError('Overwrote damaged cleanApp file');
    }
  } finally {
    dir.deleteSync(recursive: true);
  }
  print(
    'PASS durable owner: favorite/seek add, restart, edit, restart, rollback and corruption refusal',
  );
  print(
    'PASS durable owner D30: save, favorite, seek, restart, unsave while playing, cold restart and save rollback',
  );
  print(
    'PASS durable owner M6: API v1 save.set persist/rollback, duplicate-occurrence skips and cold restart restore',
  );
  print(
    'PASS durable owner M6 Wave 5: queue.list/enqueue/remove, paginated library.saved_page, cold restart and rollback',
  );
  print(
    'PASS durable owner M6 Wave 6: queue.move/mode, playlists, bookmarks, cold restart and rollback',
  );
  print(
    'PASS durable owner cleanApp: empty paused launch, persistence, paused cold restart and corruption refusal',
  );
}
