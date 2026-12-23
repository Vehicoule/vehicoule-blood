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
  final client = BridgeClient((payload) {
    final command = jsonDecode(payload);
    if (staleOnce && command['op'] == 'favorite.set') {
      staleOnce = false;
      command['client']['generation'] = '0';
      return owner.exchange(jsonEncode(command));
    }
    return owner.exchange(payload);
  });
  final item = ItemRef('track', '42');
  final life = ShellLifecycle(client, '6', item);
  try {
    if ((await life.resume()).favorite)
      throw StateError('Expected empty favorite');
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
    gate(false);
    if ((await attach).favorite || !(await queued).changed)
      throw StateError('Write raced resume');
    staleOnce = true;
    final generation = client.generation;
    if (!(await life.setFavorite(false)).changed ||
        generation == client.generation) {
      throw StateError('Expected one reattach after stale client');
    }
    final last = life.setFavorite(true);
    await life.dispose();
    if (!(await last).changed || client.isConnected)
      throw StateError('Lost write on dispose');
  } finally {
    gate(false);
    await owner.close();
  }
  print('PASS lifecycle: retired reply, write before/during resume, dispose');
}
