import 'dart:ffi';
import 'dart:io';

import 'client.dart';
import 'lifecycle.dart';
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

    // Wave 6 API v1 settings.get & settings.set: defaults, atomic validation,
    // no-op, cold SQLite v5 persistence, and rollback on damaged checkpoint.
    final v1Path = selectShellPath(dir.path, 'settings-v1');
    final v1Db = File(v1Path);
    final v1First = WireOwner(lib, 36, checkpoint: v1Path);
    try {
      final life = ShellLifecycle(
        BridgeClient(v1First.exchange),
        '36',
        ItemRef('track', '42'),
      );
      try {
        await life.resume();
        final defaults = await life.getSettings();
        if (defaults.language != 'en' ||
            defaults.theme != 'system' ||
            defaults.region != 'world' ||
            defaults.disabledProviders.isNotEmpty) {
          throw StateError('Unexpected API v1 settings defaults: $defaults');
        }
        if ((await life.setSettings(theme: 'system')).changed) {
          throw StateError('Expected no-op on identical settings.set');
        }
        var refused = false;
        try {
          await life.setSettings(language: 'fr', region: 'xx');
        } on BridgeRefusedException catch (error) {
          refused = error.refusal == 'invalid_setting';
        }
        if (!refused) {
          throw StateError('Expected invalid_setting refusal on bad region');
        }
        if ((await life.getSettings()).language != 'en') {
          throw StateError('Refused settings.set partially mutated language');
        }
        final applied = await life.setSettings(
          language: 'fr',
          theme: 'graphite',
          region: 'FR',
          providerId: '2',
          disabled: true,
        );
        if (!applied.changed ||
            applied.settings?.language != 'fr' ||
            applied.settings?.theme != 'graphite' ||
            applied.settings?.region != 'FR' ||
            applied.settings?.disabledProviders.single != '2') {
          throw StateError('API v1 settings.set did not apply: $applied');
        }
        final check = await v1First.deviceCheck(2, true);
        if (check['region'] != 'FR' ||
            check['disabled'] != true ||
            check['allowed'] != false) {
          throw StateError('API v1 settings.set not visible to deviceCheck: $check');
        }
      } finally {
        await life.dispose();
      }
    } finally {
      await v1First.close();
    }

    // Cold restart 1: API v1 settings survived; update theme and clear opt-out.
    final v1Second = WireOwner(lib, 37, checkpoint: v1Path);
    try {
      final life = ShellLifecycle(
        BridgeClient(v1Second.exchange),
        '37',
        ItemRef('track', '42'),
      );
      try {
        await life.resume();
        final restored = await life.getSettings();
        if (restored.language != 'fr' ||
            restored.theme != 'graphite' ||
            restored.region != 'FR' ||
            restored.disabledProviders.single != '2') {
          throw StateError('Cold restart 1 lost API v1 settings: $restored');
        }
        final updated = await life.setSettings(
          theme: 'zinc',
          providerId: '2',
          disabled: false,
        );
        if (!updated.changed ||
            updated.settings?.theme != 'zinc' ||
            updated.settings!.disabledProviders.isNotEmpty) {
          throw StateError('Cold restart 1 settings.set update failed');
        }
      } finally {
        await life.dispose();
      }
    } finally {
      await v1Second.close();
    }

    // Cold restart 2: updated settings survived; damaged DB rolls back writes.
    final v1Third = WireOwner(lib, 38, checkpoint: v1Path);
    try {
      final life = ShellLifecycle(
        BridgeClient(v1Third.exchange),
        '38',
        ItemRef('track', '42'),
      );
      try {
        await life.resume();
        final restored = await life.getSettings();
        if (restored.language != 'fr' ||
            restored.theme != 'zinc' ||
            restored.region != 'FR' ||
            restored.disabledProviders.isNotEmpty) {
          throw StateError('Cold restart 2 lost API v1 settings: $restored');
        }
        v1Db.writeAsStringSync('damaged');
        try {
          await life.setSettings(
            language: 'en',
            theme: 'system',
            region: 'world',
            providerId: '2',
            disabled: true,
          );
          throw StateError('Damaged checkpoint accepted API v1 settings.set');
        } on BridgeTransportException {
          final rolled = await life.getSettings();
          if (rolled != restored) {
            throw StateError(
              'Failed API v1 settings.set was not rolled back: $rolled',
            );
          }
        }
      } finally {
        await life.dispose();
      }
    } finally {
      await v1Third.close();
    }
    try {
      final unexpected = WireOwner(lib, 39, checkpoint: v1Path);
      await unexpected.close();
      throw Exception('Opened corrupt API v1 settings checkpoint');
    } on StateError catch (e) {
      if (!e.toString().contains('start owner (4)')) rethrow;
    }
    if (v1Db.readAsStringSync() != 'damaged') {
      throw StateError('Overwrote damaged API v1 settings file');
    }
  } finally {
    dir.deleteSync(recursive: true);
  }
  print(
    'PASS settings owner: region and opt-out persist across restarts, gate access, roll back on failed saves and refuse corruption',
  );
  print(
    'PASS settings owner API v1: settings.get/set defaults, atomic validation, cold restart persistence and rollback',
  );
}
