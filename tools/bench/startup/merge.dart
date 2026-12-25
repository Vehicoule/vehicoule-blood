/// Merges worker JSON from WORKER_JSON env with WALL_MS and RSS_B env into
/// one flat JSON object on stdout. Used by run.sh to combine /usr/bin/time -l
/// output with the worker's internal phase timings.
library;

import 'dart:convert';
import 'dart:io';

void main() {
  final workerRaw = Platform.environment['WORKER_JSON'];
  final wallMs = Platform.environment['WALL_MS'];
  final rssB = Platform.environment['RSS_B'];
  if (workerRaw == null || wallMs == null || rssB == null) {
    stderr.writeln('merge: missing WORKER_JSON/WALL_MS/RSS_B env');
    exit(1);
  }
  final merged = jsonDecode(workerRaw) as Map<String, dynamic>;
  merged['wallMs'] = double.parse(wallMs);
  merged['rssBytes'] = int.parse(rssB);
  stdout.writeln(jsonEncode(merged));
}
