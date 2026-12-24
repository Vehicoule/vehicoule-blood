import 'dart:ffi';
import 'dart:io';

import 'vehicoule_blood_sdk.dart';

Future<void> main(List<String> args) async {
  final library = DynamicLibrary.open(args.single);
  final root = await Directory.systemTemp.createTemp('blood-pages-');
  final tracks = List.generate(1200, (i) => '${1000 + i % 31}');
  try {
    for (final session in [72, 73]) {
      final owner = WireOwner(
        library,
        session,
        checkpoint: '${root.path}/checkpoint.db',
        cleanApp: true,
      );
      final client = BridgeClient(owner.exchange);
      try {
        await client.connect('$session');
        await client.attach();
        if (session == 72) {
          for (var start = 0; start < tracks.length; start += 60) {
            await client.enqueueMany(tracks.sublist(start, start + 60));
          }
          await client.createPlaylist('Offline');
          await client.addBookmark(
            id: '1',
            name: 'Page',
            edition: '7',
            page: '4',
            layout: '40',
          );
        }
        final queue = await client.queueListPaged(includeMode: true);
        if (session == 72) {
          final started = await client.play(queue.entries.first.entry);
          await client.reportPosition(started.active!.load, '15000');
        }
        final item = (await client.recentHistory()).single;
        if (item.kind != 'track' ||
            item.id != tracks.first ||
            (await client.recentHistory(limit: 0)).isNotEmpty) {
          throw StateError('Unexpected listening history in session $session');
        }
        if (queue.entries.length != tracks.length ||
            queue.shuffle != false ||
            queue.repeat != 'off' ||
            queue.entries.map((e) => e.entry).toSet().length != tracks.length) {
          throw StateError(
            'Queue length, occurrences or mode changed in session $session',
          );
        }
        for (final (i, row) in queue.entries.indexed) {
          if (row.trackId != tracks[i] || row.entry.session != '$session') {
            throw StateError('Unexpected occurrence at $i in session $session');
          }
        }
        if ((await client.playlistListPaged()).playlists.single.name !=
                'Offline' ||
            (await client.bookmarkListPaged(edition: '7'))
                    .bookmarks
                    .single
                    .layout !=
                '40') {
          throw StateError('Directory or bookmark changed in session $session');
        }
      } finally {
        await client.close();
        client.detach();
        await owner.close();
      }
    }
    print(
      'Native pages passed across restart with ${tracks.length} occurrences.',
    );
  } finally {
    await root.delete(recursive: true);
  }
}
