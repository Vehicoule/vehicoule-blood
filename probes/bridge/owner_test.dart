import 'dart:convert';
import 'dart:ffi';
import 'dart:io';

import 'owner.dart';
import 'replay.dart' show sameJson;
import 'wire.dart';

Future<void> main(List<String> args) async {
  final lib = DynamicLibrary.open(args.single);
  final gate = lib.lookupFunction<Void Function(Bool), void Function(bool)>(
    'vca_set_gate',
  );
  final file = File.fromUri(Platform.script.resolve('fixtures/v1.json'));
  final cases = (jsonDecode(file.readAsStringSync()) as List)
      .takeWhile((row) => row['name'] != 'seek')
      .toList();
  if (cases.length != 10) throw StateError('Unexpected fixture set');
  final owner = WireOwner(lib, 6);
  try {
    final burst = await Future.wait([
      for (final row in cases) owner.exchange(jsonEncode(row['command'])),
    ]);
    for (final (i, response) in burst.indexed) {
      final row = cases[i];
      if (!sameJson(response.map(decodeReply).toList(), [
        row['reply'],
        ...row['events'],
      ])) {
        throw StateError('Wire mismatch ${row["name"]} $response');
      }
    }
    // Queue reattachment and an old command before the owner processes either.
    gate(true);
    final attach = owner.exchange(
      jsonEncode({...cases[1]['command'] as Map, 'id': '10'}),
    );
    final stale = owner.exchange(
      jsonEncode({...cases[2]['command'] as Map, 'id': '11'}),
    );
    gate(false);
    final snapshot = decodeReply((await attach).single)['value'] as Map;
    if (snapshot['client']['generation'] != '2' ||
        decodeReply((await stale).single)['refusal'] != 'stale_client') {
      throw StateError('Attachment race');
    }
    gate(true);
    final pending = List.generate(
      16,
      (_) => owner
          .exchange('{}')
          .then(
            (_) => false,
            onError: (Object error) => error.toString().contains('(-100)'),
          ),
    );
    try {
      owner.exchange('{}');
      throw Exception('Queue overflow accepted');
    } on EnqueueFailure catch (e) {
      if (!e.full) rethrow;
    }
    await owner.close();
    if (!(await Future.wait(pending)).every((ok) => ok))
      throw StateError('Drain failed');
  } finally {
    await owner.close();
  }
  final next = WireOwner(lib, 7);
  try {
    final hello = {...cases.first['command'] as Map, 'session': '7'};
    final response = next.exchange(jsonEncode(hello));
    final accepted = decodeReply((await response).single);
    if (accepted['session'] != '7' || accepted['status'] != 'applied')
      throw StateError('Restart failed');
  } finally {
    await next.close();
  }
  final stopped = WireOwner(lib, 8);
  final stop = lib.lookupFunction<Int32 Function(), int Function()>('vca_stop');
  if (stop() != 0) throw StateError('Test stop failed');
  await Future.wait([stopped.close(), stopped.close()]);
  print(
    'PASS native wire: 10 exchanges, reattach, full queue, 16 cancellations, restart',
  );
}
