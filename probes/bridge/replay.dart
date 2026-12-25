import 'dart:convert';
import 'dart:io';

import 'wire.dart';

bool sameJson(Object? a, Object? b) {
  if (a is Map && b is Map) {
    return a.length == b.length &&
        a.keys.every((k) => b.containsKey(k) && sameJson(a[k], b[k]));
  }
  if (a is List && b is List) {
    return a.length == b.length &&
        List.generate(a.length, (i) => i).every((i) => sameJson(a[i], b[i]));
  }
  return a.runtimeType == b.runtimeType && a == b;
}

void main(List<String> args) {
  final file = File.fromUri(Platform.script.resolve('fixtures/v1.json'));
  final cases = (jsonDecode(file.readAsStringSync()) as List).cast<Map>();
  if (cases.isEmpty ||
      cases.map((c) => c['name']).toSet().length != cases.length) {
    throw StateError('Expected unique, nonempty fixture cases');
  }
  final commands = [
    for (final c in cases) ...[
      if (c['name'] == 'seek') 'prepare-playback',
      jsonEncode(c['command']),
    ],
  ];
  final run = Process.runSync(args.single, commands);
  if (run.exitCode != 0)
    throw StateError('Replay failed ${run.exitCode} ${run.stderr}');
  final lines = LineSplitter.split(run.stderr as String).iterator;
  var seq = 0;
  for (final c in cases) {
    for (final expected in [c['reply'], ...c['events'] as List]) {
      if (!lines.moveNext())
        throw StateError('Missing output for ${c["name"]}');
      final actual = decodeReply(lines.current);
      if (!sameJson(actual, expected)) {
        throw StateError('${c["name"]} expected $expected, received $actual');
      }
      if (actual['kind'] == 'event' && actual['seq'] != (++seq).toString()) {
        throw StateError('Event sequence gap in ${c["name"]}');
      }
    }
  }
  if (lines.moveNext()) throw StateError('Extra output ${lines.current}');
  print('PASS ${cases.length} API v1 exchanges and $seq events');
}
