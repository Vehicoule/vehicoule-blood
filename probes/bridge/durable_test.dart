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
  } finally {
    dir.deleteSync(recursive: true);
  }
  print(
    'PASS durable owner: favorite/seek add, restart, edit, restart, rollback and corruption refusal',
  );
  print(
    'PASS durable owner D30: save, favorite, seek, restart, unsave while playing, cold restart and save rollback',
  );
}
