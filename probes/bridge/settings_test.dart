import 'dart:ffi';
import 'dart:io';

import 'owner.dart';
import 'shell_path.dart';

// Device configuration probe: region and provider opt-out persistence across
// cold restarts, permission gating, and clean rollback when the checkpoint
// save fails. Runs against the asynchronous owner-thread bridge (async.dylib).
Future<void> main(List<String> args) async {
  final lib = DynamicLibrary.open(args.single);
  final dir = Directory.systemTemp.createTempSync('véhicoule-settings-');
  try {
    final path = selectShellPath(dir.path, 'settings');
    final db = File(path);

    // Fresh checkpoint: defaults, then configure region and provider opt-out.
    final first = WireOwner(lib, 31, checkpoint: path);
    try {
      var check = await first.deviceCheck(2, false);
      if (check['region'] != 'world' ||
          check['disabled'] != false ||
          check['allowed'] != false ||
          check['saved'] != false) {
        throw StateError('Unexpected defaults $check');
      }
      if (await first.setRegion('FR') != 0) {
        throw StateError('Region FR refused');
      }
      if (await first.setRegion('xx') != -1) {
        throw StateError('Invalid region accepted');
      }
      check = await first.deviceCheck(2, false);
      if (check['region'] != 'FR') {
        throw StateError('Invalid region mutated the settings $check');
      }
      if (await first.setProviderDisabled(2, true) != 0) {
        throw StateError('Provider opt-out refused');
      }
      check = await first.deviceCheck(2, false);
      if (check['disabled'] != true || check['allowed'] != false) {
        throw StateError('Opt-out not applied $check');
      }
      check = await first.deviceCheck(2, true);
      if (check['allowed'] != false) {
        throw StateError('Opt-out lost to a host declaration $check');
      }
    } finally {
      await first.close();
    }

    // Cold restart: region and opt-out persist and still gate access.
    final second = WireOwner(lib, 32, checkpoint: path);
    try {
      var check = await second.deviceCheck(2, false);
      if (check['region'] != 'FR' ||
          check['disabled'] != true ||
          check['allowed'] != false) {
        throw StateError('Restart lost the settings $check');
      }
      check = await second.deviceCheck(2, true);
      if (check['allowed'] != false) {
        throw StateError('Restart lost the opt-out gate $check');
      }
      // Clearing the opt-out never grants access without a host declaration.
      if (await second.setProviderDisabled(2, false) != 0) {
        throw StateError('Clearing the opt-out refused');
      }
      check = await second.deviceCheck(2, false);
      if (check['disabled'] != false || check['allowed'] != false) {
        throw StateError('Cleared opt-out granted undeclared access $check');
      }
      check = await second.deviceCheck(2, true);
      if (check['allowed'] != true) {
        throw StateError('Host declaration not honored $check');
      }
    } finally {
      await second.close();
    }

    // A second restart keeps the cleared opt-out and still refuses undeclared
    // access; a damaged checkpoint then refuses writes and rolls back cleanly.
    final third = WireOwner(lib, 33, checkpoint: path);
    try {
      var check = await third.deviceCheck(2, false);
      if (check['region'] != 'FR' ||
          check['disabled'] != false ||
          check['allowed'] != false) {
        throw StateError('Second restart lost the settings $check');
      }
      check = await third.deviceCheck(2, true);
      if (check['allowed'] != true) {
        throw StateError('Second restart lost the host declaration $check');
      }
      db.writeAsStringSync('damaged');
      if (await third.setRegion('world') != -4) {
        throw StateError('Damaged checkpoint accepted a region write');
      }
      if (await third.setProviderDisabled(2, true) != -4) {
        throw StateError('Damaged checkpoint accepted an opt-out write');
      }
      check = await third.deviceCheck(2, true);
      if (check['region'] != 'FR' ||
          check['disabled'] != false ||
          check['allowed'] != true) {
        throw StateError('Failed writes were not rolled back $check');
      }
    } finally {
      await third.close();
    }
    try {
      final unexpected = WireOwner(lib, 34, checkpoint: path);
      await unexpected.close();
      throw Exception('Opened corrupt settings checkpoint');
    } on StateError catch (e) {
      if (!e.toString().contains('start owner (4)')) rethrow;
    }
    if (db.readAsStringSync() != 'damaged') {
      throw StateError('Overwrote damaged settings file');
    }

    // Non-durable handles refuse the durable-only probe exports.
    final plain = WireOwner(lib, 35);
    try {
      if (await plain.setRegion('FR') != -1) {
        throw StateError('Non-durable handle accepted a region');
      }
      if (await plain.setProviderDisabled(2, true) != -1) {
        throw StateError('Non-durable handle accepted an opt-out');
      }
      if (await plain.setSaved(true) != -1) {
        throw StateError('Non-durable handle accepted a save');
      }
      try {
        await plain.deviceCheck(2, false);
        throw StateError('Non-durable handle accepted a device check');
      } on StateError catch (e) {
        if (!e.toString().contains('Owner response failed')) rethrow;
      }
    } finally {
      await plain.close();
    }
  } finally {
    dir.deleteSync(recursive: true);
  }
  print(
    'PASS settings owner: region and opt-out persist across restarts, gate access, roll back on failed saves and refuse corruption',
  );
}
