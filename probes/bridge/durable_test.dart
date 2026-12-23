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
        if (id != 8) {
          await life.setFavorite(id == 6);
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
  } finally {
    dir.deleteSync(recursive: true);
  }
  print(
    'PASS durable owner: add, restart, remove, restart, rollback and corruption refusal',
  );
}
