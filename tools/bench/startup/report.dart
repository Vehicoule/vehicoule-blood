/// Stats reporter for the Blood SDK startup benchmark.
///
/// Reads JSONL sample files produced by run.sh from --samples-dir, computes
/// median and p95 for wall time and peak RSS per scenario, and prints a
/// human-readable report plus a JSON summary.
///
/// Usage:
///   dart report.dart --samples-dir=DIR --runs=N \
///       --blood-bytes=N --owner-bytes=N --providers-bytes=N \
///       --seed-checkpoint-bytes=N --expected-queue=N
library;

import 'dart:convert';
import 'dart:io';

Never _fail(String message) {
  stderr.writeln('report: $message');
  exit(1);
}

Map<String, String> _parseArgs(List<String> args) {
  final result = <String, String>{};
  for (final arg in args) {
    if (!arg.startsWith('--')) _fail('unexpected argument: $arg');
    final eq = arg.indexOf('=');
    if (eq < 0) _fail('expected --key=value: $arg');
    result[arg.substring(2, eq)] = arg.substring(eq + 1);
  }
  return result;
}

double _percentileSorted(List<double> sorted, double p) {
  final rank = (p / 100.0) * (sorted.length - 1);
  final low = rank.floor();
  final high = rank.ceil();
  final frac = rank - low;
  return sorted[low] + (sorted[high] - sorted[low]) * frac;
}

Map<String, double> _stats(List<double> values) {
  if (values.isEmpty) _fail('no samples');
  final sorted = List<double>.from(values)..sort();
  final n = sorted.length;
  final median = n.isOdd
      ? sorted[n ~/ 2]
      : (sorted[n ~/ 2 - 1] + sorted[n ~/ 2]) / 2.0;
  final p95 = _percentileSorted(sorted, 95);
  return {
    'min': sorted.first,
    'median': median,
    'p95': p95,
    'max': sorted.last,
    'n': n.toDouble(),
  };
}

Future<void> main(List<String> args) async {
  final opts = _parseArgs(args);
  final samplesDir = opts['samples-dir'];
  if (samplesDir == null) _fail('missing --samples-dir');
  final dir = Directory(samplesDir);
  if (!dir.existsSync()) _fail('samples dir not found: $samplesDir');

  final bloodBytes = int.tryParse(opts['blood-bytes'] ?? '0') ?? 0;
  final ownerBytes = int.tryParse(opts['owner-bytes'] ?? '0') ?? 0;
  final providersBytes = int.tryParse(opts['providers-bytes'] ?? '0') ?? 0;
  final seedCheckpointBytes =
      int.tryParse(opts['seed-checkpoint-bytes'] ?? '0') ?? 0;
  final expectedQueue = int.tryParse(opts['expected-queue'] ?? '0') ?? 0;

  // Load samples per scenario.
  final scenarios = <String, List<Map<String, dynamic>>>{};
  for (final entity in dir.listSync()) {
    if (entity is! File) continue;
    final name = entity.uri.pathSegments.last;
    if (!name.endsWith('.jsonl')) continue;
    final scenario = name.substring(0, name.length - '.jsonl'.length);
    final lines = entity
        .readAsStringSync()
        .split('\n')
        .where((l) => l.trim().isNotEmpty);
    scenarios[scenario] = [
      for (final line in lines) jsonDecode(line) as Map<String, dynamic>,
    ];
  }

  String fmt(double v) => v.toStringAsFixed(3);
  String fmtBytes(int b) {
    if (b >= 1024 * 1024) {
      return '${(b / (1024 * 1024)).toStringAsFixed(2)} MiB ($b B)';
    }
    if (b >= 1024) return '${(b / 1024).toStringAsFixed(1)} KiB ($b B)';
    return '$b B';
  }

  final buffer = StringBuffer();
  buffer.writeln('=== Blood SDK startup benchmark ===');
  buffer.writeln('');
  buffer.writeln('Artifact sizes:');
  buffer.writeln('  libvehicoule_blood.dylib:      ${fmtBytes(bloodBytes)}');
  buffer.writeln('  libvehicoule_owner.dylib:      ${fmtBytes(ownerBytes)}');
  if (providersBytes > 0) {
    buffer.writeln(
      '  libvehicoule_providers.dylib: ${fmtBytes(providersBytes)}',
    );
  }
  buffer.writeln(
    '  seed checkpoint:             ${fmtBytes(seedCheckpointBytes)}',
  );
  buffer.writeln('  expected restored queue:     $expectedQueue entries');
  buffer.writeln('');

  final summary = <String, dynamic>{
    'artifacts': {
      'libvehicoule_blood.dylib': bloodBytes,
      'libvehicoule_owner.dylib': ownerBytes,
      if (providersBytes > 0) 'libvehicoule_providers.dylib': providersBytes,
    },
    'seedCheckpointBytes': seedCheckpointBytes,
    'expectedQueue': expectedQueue,
    'scenarios': <String, dynamic>{},
  };

  for (final scenario in ['cold', 'restore']) {
    final samples = scenarios[scenario];
    if (samples == null || samples.isEmpty) {
      buffer.writeln('Scenario $scenario: no samples');
      continue;
    }
    final wallValues = [
      for (final s in samples) (s['wallMs'] as num).toDouble(),
    ];
    final rssValues = [
      for (final s in samples) (s['rssBytes'] as num).toDouble(),
    ];
    final wall = _stats(wallValues);
    final rss = _stats(rssValues);

    // Internal phase timings (median across samples).
    final phaseKeys = <String>[
      'dlopenMs',
      'ownerStartMs',
      'connectMs',
      'attachMs',
      'queueListMs',
      'closeMs',
      'totalInternalMs',
    ];
    final phases = <String, double>{};
    for (final key in phaseKeys) {
      final values = [
        for (final s in samples)
          if (s.containsKey(key)) (s[key] as num).toDouble(),
      ];
      if (values.isNotEmpty) phases[key] = _stats(values)['median']!;
    }

    buffer.writeln('Scenario: $scenario (${samples.length} runs)');
    buffer.writeln('  Wall time (process, /usr/bin/time):');
    buffer.writeln(
      '    median ${fmt(wall['median']!)} ms   p95 ${fmt(wall['p95']!)} ms'
      '   min ${fmt(wall['min']!)}   max ${fmt(wall['max']!)}',
    );
    buffer.writeln('  Peak RSS (maximum resident set size):');
    buffer.writeln(
      '    median ${fmtBytes(rss['median']!.round())}'
      '   p95 ${fmtBytes(rss['p95']!.round())}'
      '   max ${fmtBytes(rss['max']!.round())}',
    );
    buffer.writeln('  Internal phase medians (ms):');
    for (final entry in phases.entries) {
      buffer.writeln('    ${entry.key}: ${fmt(entry.value)}');
    }
    buffer.writeln('');

    summary['scenarios'][scenario] = {
      'runs': samples.length,
      'wallMs': wall,
      'rssBytes': rss,
      'phaseMediansMs': phases,
    };
  }

  print(buffer.toString());
  print('---JSON---');
  print(jsonEncode(summary));
}
