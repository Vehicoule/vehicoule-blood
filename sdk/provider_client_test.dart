/// End-to-end Dart FFI test against the built macOS `libvehicoule_providers.dylib`.
///
/// Usage:
///   dart sdk/provider_client_test.dart [path/to/libvehicoule_providers.dylib]
///
/// Defaults to `sdk/dist/macos/libvehicoule_providers.dylib` relative to this script.
import 'dart:ffi';
import 'dart:io';

import 'provider_client.dart';

void _expect(bool condition, String message) {
  if (!condition) {
    throw StateError('Assertion failed: $message');
  }
}

void _expectErrorCode(
  void Function() action,
  int expectedCode,
  String description,
) {
  try {
    action();
  } on ProviderHostException catch (e) {
    if (e.code != expectedCode) {
      throw StateError(
        'Expected error code $expectedCode for $description, got ${e.code} ($e)',
      );
    }
    return;
  }
  throw StateError('Expected ProviderHostException($expectedCode) for $description');
}

void main(List<String> args) {
  final defaultPath = File.fromUri(
    Platform.script.resolve('dist/macos/libvehicoule_providers.dylib'),
  ).path;
  final libPath = args.isNotEmpty ? args.first : defaultPath;
  if (!File(libPath).existsSync()) {
    stderr.writeln('error: provider library not found at $libPath');
    exit(2);
  }

  final lib = DynamicLibrary.open(libPath);
  final tempRoot = Directory.systemTemp.createTempSync('vehicoule-sdk-dart-');
  try {
    final trustDir = Directory('${tempRoot.path}/trust');

    // -----------------------------------------------------------------------
    // 1. Open session with trust directory, verify initial status
    // -----------------------------------------------------------------------
    final host1 = ProviderHost.open(lib, trustDir: trustDir.path);
    try {
      _expect(host1.handle > 0, 'open must yield non-zero handle');
      _expect(
        host1.nativeHandle == host1.handle,
        'nativeHandle must expose the session handle id',
      );
      _expect(!host1.isClosed, 'fresh host must not be closed');

      final initialStatus = host1.status();
      _expect(!initialStatus.liveMode, 'offline session liveMode must be false');
      _expect(initialStatus.plugins.length == 2, 'catalogue must contain 2 plugins');

      final ytm0 = initialStatus.pluginById(ProviderHost.ytmPluginId);
      final lrc0 = initialStatus.pluginById(ProviderHost.lrclibPluginId);
      _expect(ytm0 != null && lrc0 != null, 'both YTM and LRCLIB must appear in status');
      _expect(!ytm0!.active && !ytm0.installed, 'YTM starts inactive and uninstalled');
      _expect(!lrc0!.active && !lrc0.installed, 'LRCLIB starts inactive and uninstalled');
      _expect(ytm0.cooldownMs == 0 && lrc0.cooldownMs == 0, 'initial cooldown is 0');

      // Calling before activation fails with -7 (notActive).
      _expectErrorCode(
        () => host1.search(
          ProviderHost.ytmPluginId,
          query: 'Queen Bohemian Rhapsody',
          kind: 'tracks',
          limit: 5,
        ),
        ProviderHostException.notActive,
        'search before activate',
      );
      _expectErrorCode(
        () => host1.catalogHome(ProviderHost.ytmPluginId),
        ProviderHostException.notActive,
        'catalogHome before activate',
      );
      _expectErrorCode(
        () => host1.catalogAlbum(
          ProviderHost.ytmPluginId,
          providerId: 'MPREb_test',
        ),
        ProviderHostException.notActive,
        'catalogAlbum before activate',
      );
      _expectErrorCode(
        () => host1.catalogArtist(
          ProviderHost.ytmPluginId,
          providerId: 'UCtest',
        ),
        ProviderHostException.notActive,
        'catalogArtist before activate',
      );
      _expectErrorCode(
        () => host1.catalogPlaylist(
          ProviderHost.ytmPluginId,
          providerId: 'VLPL_test',
        ),
        ProviderHostException.notActive,
        'catalogPlaylist before activate',
      );

      // ---------------------------------------------------------------------
      // 2. Activate both YTM & LRCLIB and verify status
      // ---------------------------------------------------------------------
      host1.activate(ProviderHost.ytmPluginId);
      host1.activate(ProviderHost.lrclibPluginId);

      final activeStatus = host1.status();
      final ytm1 = activeStatus.pluginById(ProviderHost.ytmPluginId)!;
      final lrc1 = activeStatus.pluginById(ProviderHost.lrclibPluginId)!;
      _expect(ytm1.active && ytm1.installed, 'YTM must be active and installed');
      _expect(lrc1.active && lrc1.installed, 'LRCLIB must be active and installed');
      _expect(ytm1.capabilities.contains('search'), 'YTM advertises search capability');
      _expect(lrc1.capabilities.contains('lyrics'), 'LRCLIB advertises lyrics capability');

      // ---------------------------------------------------------------------
      // 3. Search via YTM Wasm guest & opaque artwork token verification
      // ---------------------------------------------------------------------
      final search = host1.search(
        ProviderHost.ytmPluginId,
        query: 'Queen Bohemian Rhapsody',
        kind: 'tracks',
        limit: 5,
      );
      _expect(search.pluginId == ProviderHost.ytmPluginId, 'search pluginId matches');
      _expect(search.query == 'Queen Bohemian Rhapsody', 'search query echoes input');
      _expect(search.items.isNotEmpty, 'search returns recorded hits');
      final first = search.items.first;
      _expect(first.providerId == 'BSTsnWoslP4', 'first hit providerId is BSTsnWoslP4');
      _expect(first.pluginId == ProviderHost.ytmPluginId, 'item pluginId matches');
      _expect(first.kind == 'track', 'item kind normalized to track');
      _expect(first.title.contains('Bohemian Rhapsody'), 'item title matches');
      _expect(first.artists.contains('Queen'), 'item artists contain Queen');
      _expect(
        first.artworkAsset != null &&
            first.artworkAsset!.startsWith('media:remote:') &&
            !first.artworkAsset!.contains('https://'),
        'search item exposes opaque artworkAsset token without raw URL',
      );
      _expectErrorCode(
        () => host1.fetchArtwork(first.artworkAsset!),
        ProviderHostException.unsupported,
        'fetchArtwork in offline session fails closed with unsupported',
      );
      _expectErrorCode(
        () => host1.fetchArtwork('https://lh3.googleusercontent.com/raw'),
        ProviderHostException.invalidArgs,
        'fetchArtwork rejects raw HTTPS URL',
      );
      _expectErrorCode(
        () => host1.fetchArtwork(
          'media:remote:00000000000000000000000000000000',
        ),
        ProviderHostException.hostError,
        'fetchArtwork reports miss for unregistered token',
      );

      // ---------------------------------------------------------------------
      // 4. Resolve via YTM Wasm guest (sanitized metadata, HTTPS validated)
      // ---------------------------------------------------------------------
      final stream = host1.resolve(
        ProviderHost.ytmPluginId,
        id: first.providerId,
      );
      _expect(stream.id == 'BSTsnWoslP4', 'resolved id matches');
      _expect(stream.pluginId == ProviderHost.ytmPluginId, 'resolve pluginId matches');
      _expect(stream.streamCount > 0, 'resolved at least one HTTPS stream');
      _expect(stream.mimeType.isNotEmpty, 'resolved stream has mimeType');

      // ---------------------------------------------------------------------
      // 5. Lyrics via LRCLIB Wasm guest
      // ---------------------------------------------------------------------
      final lyrics = host1.lyrics(
        ProviderHost.lrclibPluginId,
        title: 'Bohemian Rhapsody',
        artist: 'Queen',
        album: 'A Night At The Opera',
        durationMs: 354000,
      );
      _expect(lyrics.providerId == '19080', 'LRCLIB providerId is 19080');
      _expect(lyrics.trackName == 'Bohemian Rhapsody', 'LRCLIB trackName matches');
      _expect(lyrics.artistName == 'Queen', 'LRCLIB artistName matches');
      _expect(!lyrics.instrumental, 'Bohemian Rhapsody is not instrumental');
      _expect(lyrics.hasSyncedLyrics, 'LRCLIB returned synced lyrics');
      _expect(lyrics.hasPlainLyrics, 'LRCLIB returned plain lyrics');

      // ---------------------------------------------------------------------
      // 6. Deactivate YTM and confirm grant retirement & peer isolation
      // ---------------------------------------------------------------------
      host1.deactivate(ProviderHost.ytmPluginId);
      final afterDeact = host1.status();
      _expect(
        !afterDeact.pluginById(ProviderHost.ytmPluginId)!.active,
        'YTM must be inactive after deactivate',
      );
      _expect(
        afterDeact.pluginById(ProviderHost.lrclibPluginId)!.active,
        'LRCLIB must remain active when YTM is deactivated',
      );
      _expectErrorCode(
        () => host1.resolve(ProviderHost.ytmPluginId, id: 'BSTsnWoslP4'),
        ProviderHostException.notActive,
        'resolve after YTM deactivate',
      );
      // LRCLIB continues working cleanly.
      final lyricsAfter = host1.lyrics(
        ProviderHost.lrclibPluginId,
        title: 'Bohemian Rhapsody',
        artist: 'Queen',
        durationMs: 354000,
      );
      _expect(
        lyricsAfter.providerId == '19079' && lyricsAfter.hasSyncedLyrics,
        'LRCLIB unaffected by YTM deactivate',
      );

      // ---------------------------------------------------------------------
      // 7. Close session 1 (and verify idempotent double-close)
      // ---------------------------------------------------------------------
      _expect(host1.close(), 'first close must return true');
      _expect(host1.isClosed, 'host1 must report isClosed == true');
      _expect(!host1.close(), 'second close must return false');
      _expectErrorCode(
        () => host1.status(),
        ProviderHostException.invalidArgs,
        'status on closed session',
      );
    } finally {
      host1.close();
    }

    // -----------------------------------------------------------------------
    // 8. Second open against the same trustDir: offline persistence/reactivate
    // -----------------------------------------------------------------------
    final host2 = ProviderHost.open(lib, trustDir: trustDir.path);
    try {
      final restoredStatus0 = host2.status();
      final ytmRest0 = restoredStatus0.pluginById(ProviderHost.ytmPluginId)!;
      final lrcRest0 = restoredStatus0.pluginById(ProviderHost.lrclibPluginId)!;
      _expect(ytmRest0.installed && !ytmRest0.active, 'YTM persisted on disk, inactive on restart');
      _expect(lrcRest0.installed && !lrcRest0.active, 'LRCLIB persisted on disk, inactive on restart');

      host2.reactivate(ProviderHost.ytmPluginId);
      host2.reactivate(ProviderHost.lrclibPluginId);

      final restoredStatus1 = host2.status();
      _expect(
        restoredStatus1.pluginById(ProviderHost.ytmPluginId)!.active,
        'YTM reactivated offline',
      );
      _expect(
        restoredStatus1.pluginById(ProviderHost.lrclibPluginId)!.active,
        'LRCLIB reactivated offline',
      );

      final search2 = host2.search(
        ProviderHost.ytmPluginId,
        query: 'Queen Bohemian Rhapsody',
        kind: 'tracks',
        limit: 5,
      );
      _expect(search2.items.first.providerId == 'BSTsnWoslP4', 'offline reactivated YTM search works');

      final resolve2 = host2.resolve(ProviderHost.ytmPluginId, id: 'BSTsnWoslP4');
      _expect(resolve2.streamCount > 0, 'offline reactivated YTM resolve works');

      final lyrics2 = host2.lyrics(
        ProviderHost.lrclibPluginId,
        title: 'Bohemian Rhapsody',
        artist: 'Queen',
        durationMs: 354000,
      );
      _expect(lyrics2.hasSyncedLyrics, 'offline reactivated LRCLIB lyrics work');
    } finally {
      _expect(host2.close(), 'host2 close must return true');
    }

    // -----------------------------------------------------------------------
    // 9. Fail-closed tamper refusal across a third open
    // -----------------------------------------------------------------------
    final tamperedDir = Directory('${tempRoot.path}/tampered')..createSync();
    for (final entity in trustDir.listSync()) {
      if (entity is File) {
        final name = entity.uri.pathSegments.last;
        entity.copySync('${tamperedDir.path}/$name');
      }
    }
    File('${tamperedDir.path}/org.vehicoule.ytm.installed.json').writeAsStringSync(
      '{"version":"0.4.1","sha256":"${'0' * 64}"}',
    );

    final host3 = ProviderHost.open(lib, trustDir: tamperedDir.path);
    try {
      _expectErrorCode(
        () => host3.reactivate(ProviderHost.ytmPluginId),
        ProviderHostException.tampered,
        'reactivate with tampered sha256',
      );
      _expect(
        !host3.status().pluginById(ProviderHost.ytmPluginId)!.active,
        'tampered plugin must remain inactive',
      );
    } finally {
      _expect(host3.close(), 'host3 close must return true');
    }

    // -----------------------------------------------------------------------
    // 10. Live mode session handling (enabled when VCP_LIVE=1, refused otherwise)
    // -----------------------------------------------------------------------
    final liveBuild = Platform.environment['VCP_LIVE'] == '1';
    if (liveBuild) {
      final liveHost = ProviderHost.open(lib, liveMode: true);
      try {
        _expect(liveHost.nativeHandle > 0, 'live session must have non-zero handle');
        final liveStatus = liveHost.status();
        _expect(liveStatus.liveMode, 'live session must report liveMode == true');
        _expect(
          liveStatus.plugins.length == 2,
          'live session catalogue must contain 2 plugins',
        );
      } finally {
        _expect(liveHost.close(), 'liveHost close must return true');
      }
    } else {
      _expectErrorCode(
        () => ProviderHost.open(lib, liveMode: true),
        0,
        'live mode in offline build',
      );
    }

    print(
      'PASS Dart provider_client E2E (${liveBuild ? 'live' : 'offline'} build): '
      'open, status, nativeHandle, activate (YTM+LRCLIB), search+artworkAsset, '
      'catalog gating, artwork checks, resolve, lyrics, deactivate, '
      'offline persistence/reactivate, tamper refusal, close',
    );
  } finally {
    tempRoot.deleteSync(recursive: true);
  }
}
