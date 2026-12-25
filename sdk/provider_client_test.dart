/// End-to-end Dart FFI test against the built macOS `libvehicoule_providers.dylib`.
///
/// Usage:
///   dart sdk/provider_client_test.dart [path/to/libvehicoule_providers.dylib]
///
/// Defaults to `sdk/dist/macos/libvehicoule_providers.dylib` relative to this script.
import 'dart:convert';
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
  // ---------------------------------------------------------------------
  // 0. Wire 1.2 model parsing (pure Dart, no native calls)
  // ---------------------------------------------------------------------
  final navButton = ProviderCatalogNavButton.fromJson({
    'label': 'Moods & genres',
    'colorArgb': 4278190286,
    'browseId': 'FEmusic_moods_and_genres_category',
    'params': 'agIQBA',
  });
  _expect(navButton.label == 'Moods & genres', 'nav button label parsed');
  _expect(navButton.colorArgb == 4278190286, 'nav button colorArgb parsed');
  _expect(
    navButton.browseId == 'FEmusic_moods_and_genres_category',
    'nav button browseId parsed',
  );
  _expect(navButton.params == 'agIQBA', 'nav button params parsed');

  // Snake_case keys (host SDK emission) parse identically; absent optionals
  // stay null.
  final navButtonSnake = ProviderCatalogNavButton.fromJson({
    'label': 'Pop',
    'color_argb': 4294967295,
    'browse_id': 'FEmusic_moods_and_genres_category',
  });
  _expect(navButtonSnake.colorArgb == 4294967295, 'snake color_argb parsed');
  _expect(
    navButtonSnake.browseId == 'FEmusic_moods_and_genres_category',
    'snake browse_id parsed',
  );
  _expect(navButtonSnake.params == null, 'absent params stays null');

  final shelfWithButtons = ProviderCatalogShelf.fromJson({
    'id': 'FEmusic_explore',
    'title': 'Moods & genres',
    'items': <Object?>[],
    'buttons': [
      {
        'label': 'Chill',
        'color_argb': 4278190286,
        'browse_id': 'FEmusic_moods_and_genres_category',
        'params': 'agIQBA',
      },
    ],
  });
  _expect(shelfWithButtons.buttons.length == 1, 'shelf buttons parsed');
  _expect(
    shelfWithButtons.buttons.first.label == 'Chill',
    'shelf button label parsed',
  );
  // Backwards compatibility: shelves without buttons default to const [].
  final shelfNoButtons = ProviderCatalogShelf.fromJson({
    'title': 'Quick Picks',
    'items': <Object?>[],
  });
  _expect(shelfNoButtons.buttons.isEmpty, 'absent buttons default to empty');

  final exploreResult = ProviderCatalogExploreResult.fromJson({
    'plugin_id': ProviderHost.ytmPluginId,
    'shelves': [
      {
        'title': 'Moods & genres',
        'items': <Object?>[],
        'buttons': [
          {'label': 'Pop', 'browseId': 'FEmusic_moods_and_genres_category'},
        ],
      },
    ],
  });
  _expect(
    exploreResult.pluginId == ProviderHost.ytmPluginId,
    'explore result pluginId parsed',
  );
  _expect(
    exploreResult.shelves.first.buttons.first.browseId ==
        'FEmusic_moods_and_genres_category',
    'explore result shelf buttons parsed',
  );

  final categoryResult = ProviderCatalogCategoryResult.fromJson({
    'plugin_id': ProviderHost.ytmPluginId,
    'title': 'Chill',
    'shelves': <Object?>[],
    'continuation': 'cont-token',
  });
  _expect(categoryResult.title == 'Chill', 'category result title parsed');
  _expect(
    categoryResult.continuation == 'cont-token',
    'category result continuation parsed',
  );

  final moodsGenresResult = ProviderCatalogMoodsGenresResult.fromJson({
    'plugin_id': ProviderHost.ytmPluginId,
    'shelves': <Object?>[],
  });
  _expect(
    moodsGenresResult.shelves.isEmpty,
    'moods & genres result shelves parsed',
  );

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
      _expectErrorCode(
        () => host1.lyricsSearch(
          ProviderHost.ytmPluginId,
          lyricQuery: 'caught in a landslide no escape from reality',
        ),
        ProviderHostException.notActive,
        'lyricsSearch before activate',
      );
      // Wire 1.2 explore endpoints gate on activation like every other call
      // (also proves the new symbols exist in the loaded dylib: a missing
      // symbol would throw unsupported (-5) instead of notActive (-7)).
      _expectErrorCode(
        () => host1.catalogExplore(ProviderHost.ytmPluginId),
        ProviderHostException.notActive,
        'catalogExplore before activate',
      );
      _expectErrorCode(
        () => host1.catalogMoodsGenres(ProviderHost.ytmPluginId),
        ProviderHostException.notActive,
        'catalogMoodsGenres before activate',
      );
      _expectErrorCode(
        () => host1.catalogCategory(
          ProviderHost.ytmPluginId,
          params: 'agIQBA',
        ),
        ProviderHostException.notActive,
        'catalogCategory before activate',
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
      // 5b. Lyrics search via YTM Wasm guest + typed error detail preservation
      // ---------------------------------------------------------------------
      final lyricsSearch = host1.lyricsSearch(
        ProviderHost.ytmPluginId,
        lyricQuery: 'caught in a landslide no escape from reality',
        limit: 5,
      );
      _expect(
        lyricsSearch.pluginId == ProviderHost.ytmPluginId,
        'lyricsSearch pluginId matches',
      );
      _expect(
        lyricsSearch.query == 'caught in a landslide no escape from reality',
        'lyricsSearch query echoes input',
      );
      _expect(
        lyricsSearch.candidates.isNotEmpty,
        'lyricsSearch returns recorded candidates',
      );
      _expect(
        lyricsSearch.candidates.length <= 5,
        'lyricsSearch respects the limit',
      );
      _expect(
        lyricsSearch.candidates.every(
          (c) => c.pluginId == ProviderHost.ytmPluginId,
        ),
        'lyricsSearch candidate pluginId matches',
      );
      _expect(
        lyricsSearch.candidates.any(
          (c) => c.title.contains('Bohemian Rhapsody'),
        ),
        'lyricsSearch finds Bohemian Rhapsody for the lyric line',
      );
      _expect(
        lyricsSearch.candidates.every(
          (c) =>
              c.artworkAsset == null ||
              !c.artworkAsset!.contains('https://'),
        ),
        'lyricsSearch candidates never expose raw artwork URLs',
      );

      // LRCLIB lacks the lyrics-search capability: the guest rejects the method
      // with unsupported_format -> unsupported (-5), and the typed contract
      // error code is preserved across the C ABI via vcp_last_error.
      try {
        host1.lyricsSearch(
          ProviderHost.lrclibPluginId,
          lyricQuery: 'caught in a landslide no escape from reality',
        );
        throw StateError(
          'Expected ProviderHostException(unsupported) for LRCLIB lyricsSearch',
        );
      } on ProviderHostException catch (e) {
        _expect(
          e.code == ProviderHostException.unsupported,
          'LRCLIB lyricsSearch maps to unsupported, got ${e.code}',
        );
        _expect(
          e.errorCode == 'unsupported_format',
          'typed errorCode preserved across the ABI, got ${e.errorCode}',
        );
        _expect(e.providerCode == null, 'no providerCode for unsupported_format');
        _expect(e.retryAfterMs == null, 'no retryAfterMs for unsupported_format');
      }

      // LRCLIB no_match (recorded 404 TrackNotFound) preserves the vetted
      // provider code across the C ABI on the generic host error code.
      try {
        host1.lyrics(
          ProviderHost.lrclibPluginId,
          title: 'Time',
          artist: 'Hans Zimmer',
          durationMs: 100000,
        );
        throw StateError(
          'Expected ProviderHostException(hostError) for LRCLIB no_match',
        );
      } on ProviderHostException catch (e) {
        _expect(
          e.code == ProviderHostException.hostError,
          'LRCLIB no_match maps to hostError, got ${e.code}',
        );
        _expect(
          e.errorCode == 'no_match',
          'typed errorCode no_match preserved, got ${e.errorCode}',
        );
        _expect(
          e.providerCode == 'TrackNotFound',
          'providerCode TrackNotFound preserved, got ${e.providerCode}',
        );
        _expect(e.retryAfterMs == null, 'no retryAfterMs for no_match');
      }

      // ---------------------------------------------------------------------
      // Published YTM rejects these methods before HTTP. The dev guest
      // understands them but the offline transport has no browse recordings.
      final hasExplore = ytm1.capabilities.contains('catalog-explore');
      _expect(
        hasExplore == (Platform.environment['VCP_BLOOD_PLUGINS'] == '1'),
        'YTM capabilities must match the selected guest build',
      );
      for (final entry in [
        (
          'catalogExplore',
          () => host1.catalogExplore(ProviderHost.ytmPluginId, hl: 'en', gl: 'US'),
        ),
        (
          'catalogMoodsGenres',
          () => host1.catalogMoodsGenres(ProviderHost.ytmPluginId),
        ),
        (
          'catalogCategory',
          () => host1.catalogCategory(
            ProviderHost.ytmPluginId,
            params: 'agIQBA',
          ),
        ),
      ]) {
        try {
          entry.$2();
          throw StateError(
            'Expected offline refusal for YTM ${entry.$1}',
          );
        } on ProviderHostException catch (e) {
          if (hasExplore) {
            _expect(
              e.code == ProviderHostException.policyDenied,
              'Unrecorded YTM ${entry.$1} must be denied offline, got $e',
            );
            continue;
          }
          _expect(
            e.code == ProviderHostException.unsupported,
            'YTM ${entry.$1} maps to unsupported, got ${e.code}',
          );
          _expect(
            e.errorCode == 'unsupported_format',
            'YTM ${entry.$1} preserves errorCode unsupported_format, got ${e.errorCode}',
          );
          _expect(
            e.providerCode == null,
            'YTM ${entry.$1} has no providerCode for unsupported_format',
          );
        }
      }

      // LRCLIB (wire 1.0 guest) rejects the explore methods the same way.
      try {
        host1.catalogExplore(ProviderHost.lrclibPluginId);
        throw StateError(
          'Expected ProviderHostException(unsupported) for LRCLIB catalogExplore',
        );
      } on ProviderHostException catch (e) {
        _expect(
          e.code == ProviderHostException.unsupported,
          'LRCLIB catalogExplore maps to unsupported, got ${e.code}',
        );
        _expect(
          e.errorCode == 'unsupported_format',
          'LRCLIB catalogExplore preserves errorCode, got ${e.errorCode}',
        );
      }

      // catalogCategory rejects a missing/empty params host-side with
      // invalidArgs (-1) before any plugin invocation.
      _expectErrorCode(
        () => host1.catalogCategory(ProviderHost.ytmPluginId, params: ''),
        ProviderHostException.invalidArgs,
        'catalogCategory with empty params',
      );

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
    final suffix = Platform.environment['VCP_BLOOD_PLUGINS'] == '1' ? '/blood-v12' : '';
    final source = Directory('${trustDir.path}$suffix');
    final target = Directory('${tamperedDir.path}$suffix')..createSync();
    for (final entity in source.listSync()) {
      if (entity is File) {
        final name = entity.uri.pathSegments.last;
        entity.copySync('${target.path}/$name');
      }
    }
    final installed = File('${target.path}/org.vehicoule.ytm.installed.json');
    final record = jsonDecode(installed.readAsStringSync()) as Map<String, dynamic>;
    _expect(record['sha256'] is String, 'installed record has a digest');
    record['sha256'] = '0' * 64;
    installed.writeAsStringSync(jsonEncode(record));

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
      'catalog gating, artwork checks, resolve, lyrics, lyricsSearch, '
      'explore endpoints (wire 1.2 models + unsupported_format on 1.1 fixtures), '
      'typed error details (errorCode/providerCode), deactivate, '
      'offline persistence/reactivate, tamper refusal, close',
    );
  } finally {
    tempRoot.deleteSync(recursive: true);
  }
}
