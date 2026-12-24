/// Pure-Dart shape tests for the Vehicoule provider client JSON models.
///
/// Runs the SAME JSON fixtures against both client copies:
///   - the SDK source of truth (`provider_client.dart`, imported as `sdk`)
///   - the generated Flutter copy in the sibling checkout
///     (`../../vehicoule/apps/flutter/lib/blood/blood_provider_client.dart`,
///     imported as `flutter`)
/// so any behavioral drift between the two copies fails here. The Flutter
/// copy is this SDK file formatted at page width 100; formatting-only
/// differences are expected and not checked — behavior is.
///
/// No native provider host is loaded and no `vcp_*` FFI call is made: only
/// `fromJson` parsing, `ProviderHostException` formatting and the local
/// `ProviderHost.requireCategoryParams` validation run. Requires the sibling
/// `vehicoule` checkout at `../../vehicoule` relative to this file.
///
/// Usage: dart sdk/provider_shapes_test.dart
import 'dart:convert';
import 'dart:io';

import 'provider_client.dart' as sdk;
import '../../vehicoule/apps/flutter/lib/blood/blood_provider_client.dart'
    as flutter;

int _checks = 0;
final List<String> _failures = <String>[];

void _expect(bool condition, String message) {
  _checks += 1;
  if (!condition) _failures.add(message);
}

void _fail(String message) {
  _checks += 1;
  _failures.add(message);
}

/// Asserts [fn] throws a [FormatException] (the nav-button required-field
/// validation) and records a failure otherwise.
void _expectFormatException(void Function() fn, String ctx) {
  try {
    fn();
  } on FormatException {
    _expect(true, '$ctx: FormatException thrown');
    return;
  } catch (e) {
    _fail('$ctx: expected FormatException, got ${e.runtimeType}: $e');
    return;
  }
  _fail('$ctx: expected FormatException, nothing was thrown');
}

/// Asserts [fn] throws a [ProviderHostException] (from either copy) whose
/// code equals [expectedCode] and whose operation equals [expectedOperation].
void _expectHostException(
  void Function() fn,
  String ctx, {
  required int expectedCode,
  required String expectedOperation,
}) {
  int? code;
  String? operation;
  try {
    fn();
  } on sdk.ProviderHostException catch (e) {
    code = e.code;
    operation = e.operation;
  } on flutter.ProviderHostException catch (e) {
    code = e.code;
    operation = e.operation;
  } catch (e) {
    _fail('$ctx: expected ProviderHostException, got ${e.runtimeType}: $e');
    return;
  }
  if (code == null) {
    _fail('$ctx: expected ProviderHostException, nothing was thrown');
    return;
  }
  _expect(code == expectedCode, '$ctx: code == $expectedCode, got $code');
  _expect(
    operation == expectedOperation,
    '$ctx: operation == $expectedOperation, got $operation',
  );
}

/// Asserts [fn] throws anything at all (used for strict required-field casts
/// whose exact error type is a Dart cast TypeError, not part of the contract).
void _expectThrows(void Function() fn, String ctx) {
  try {
    fn();
  } catch (_) {
    _expect(true, '$ctx: threw as expected');
    return;
  }
  _fail('$ctx: expected an exception, nothing was thrown');
}

/// Canonical JSON of a parsed model, used to compare the two copies
/// field-by-field regardless of their distinct Dart types.
String _same(String ctx, Map<String, Object?> a, Map<String, Object?> b) {
  final encoded = jsonEncode(a);
  _expect(encoded == jsonEncode(b), '$ctx: copies agree ($encoded)');
  return encoded;
}

Map<String, Object?> _navButtonJson(dynamic b) => <String, Object?>{
  'label': b.label,
  'colorArgb': b.colorArgb,
  'browseId': b.browseId,
  'params': b.params,
};

Map<String, Object?> _catalogItemJson(dynamic i) => <String, Object?>{
  'providerId': i.providerId,
  'pluginId': i.pluginId,
  'kind': i.kind,
  'title': i.title,
  'subtitle': i.subtitle,
  'artworkAsset': i.artworkAsset,
  'explicit': i.explicit,
};

Map<String, Object?> _shelfJson(dynamic s) => <String, Object?>{
  'id': s.id,
  'title': s.title,
  'subtitle': s.subtitle,
  'items': <Object?>[for (final i in s.items) _catalogItemJson(i)],
  'buttons': <Object?>[for (final b in s.buttons) _navButtonJson(b)],
};

Map<String, Object?> _trackJson(dynamic t) => <String, Object?>{
  'providerId': t.providerId,
  'pluginId': t.pluginId,
  'title': t.title,
  'artists': t.artists,
  'album': t.album,
  'albumId': t.albumId,
  'trackNumber': t.trackNumber,
  'discNumber': t.discNumber,
  'durationMs': t.durationMs,
  'isrc': t.isrc,
  'explicit': t.explicit,
  'artworkAsset': t.artworkAsset,
};

Map<String, Object?> _searchItemJson(dynamic i) => <String, Object?>{
  'providerId': i.providerId,
  'pluginId': i.pluginId,
  'kind': i.kind,
  'title': i.title,
  'artists': i.artists,
  'album': i.album,
  'durationMs': i.durationMs,
  'artworkAsset': i.artworkAsset,
};

Map<String, Object?> _lyricsCandidateJson(dynamic c) => <String, Object?>{
  'providerId': c.providerId,
  'pluginId': c.pluginId,
  'title': c.title,
  'artists': c.artists,
  'album': c.album,
  'durationMs': c.durationMs,
  'isrc': c.isrc,
  'explicit': c.explicit,
  'artworkAsset': c.artworkAsset,
};

Map<String, Object?> _pluginStatusJson(dynamic p) => <String, Object?>{
  'id': p.id,
  'name': p.name,
  'version': p.version,
  'installed': p.installed,
  'active': p.active,
  'capabilities': p.capabilities,
  'cooldownMs': p.cooldownMs,
};

const String _ytm = 'org.vehicoule.ytm';
const String _lrclib = 'org.vehicoule.lrclib';
const String _categoryBrowseId = 'FEmusic_moods_and_genres_category';

// ---------------------------------------------------------------------------
// Nav button: required label/browseId validation + key aliases
// ---------------------------------------------------------------------------

void _checkNavButtons() {
  // CamelCase wire 1.2 spelling (plugin -> host wire shape).
  final wire = <String, Object?>{
    'label': 'Chill',
    'colorArgb': 4278190286,
    'browseId': _categoryBrowseId,
    'params': 'agIQBA_chill',
  };
  final sdkWire = sdk.ProviderCatalogNavButton.fromJson(wire);
  final fltWire = flutter.ProviderCatalogNavButton.fromJson(wire);
  _same('navButton wire', _navButtonJson(sdkWire), _navButtonJson(fltWire));
  _expect(sdkWire.label == 'Chill', 'navButton wire: sdk label');
  _expect(fltWire.label == 'Chill', 'navButton wire: flutter label');
  _expect(sdkWire.colorArgb == 4278190286, 'navButton wire: colorArgb');
  _expect(
    sdkWire.browseId == _categoryBrowseId,
    'navButton wire: browseId',
  );
  _expect(sdkWire.params == 'agIQBA_chill', 'navButton wire: params');

  // Snake_case sanitized host spelling (SdkCatalogNavButton emission).
  final host = <String, Object?>{
    'label': 'Focus',
    'color_argb': 4294967295,
    'browse_id': _categoryBrowseId,
  };
  final sdkHost = sdk.ProviderCatalogNavButton.fromJson(host);
  final fltHost = flutter.ProviderCatalogNavButton.fromJson(host);
  _same('navButton host', _navButtonJson(sdkHost), _navButtonJson(fltHost));
  _expect(sdkHost.colorArgb == 4294967295, 'navButton host: color_argb');
  _expect(
    sdkHost.browseId == _categoryBrowseId,
    'navButton host: browse_id alias',
  );
  _expect(sdkHost.params == null, 'navButton host: absent params stays null');
  _expect(fltHost.params == null, 'navButton host: flutter params null');

  // Required by the real host schema (SdkCatalogNavButton.label/browse_id are
  // non-optional strings): missing or non-string values must be rejected
  // instead of silently defaulting to ''.
  _expectFormatException(
    () => sdk.ProviderCatalogNavButton.fromJson(
      <String, Object?>{'browseId': _categoryBrowseId},
    ),
    'navButton missing label (sdk)',
  );
  _expectFormatException(
    () => flutter.ProviderCatalogNavButton.fromJson(
      <String, Object?>{'browseId': _categoryBrowseId},
    ),
    'navButton missing label (flutter)',
  );
  _expectFormatException(
    () => sdk.ProviderCatalogNavButton.fromJson(
      <String, Object?>{'label': 'Pop'},
    ),
    'navButton missing browseId+browse_id (sdk)',
  );
  _expectFormatException(
    () => flutter.ProviderCatalogNavButton.fromJson(
      <String, Object?>{'label': 'Pop'},
    ),
    'navButton missing browseId+browse_id (flutter)',
  );
  _expectFormatException(
    () => sdk.ProviderCatalogNavButton.fromJson(
      <String, Object?>{'label': 42, 'browse_id': _categoryBrowseId},
    ),
    'navButton non-string label (sdk)',
  );
  _expectFormatException(
    () => flutter.ProviderCatalogNavButton.fromJson(
      <String, Object?>{'label': null, 'browse_id': _categoryBrowseId},
    ),
    'navButton null label (flutter)',
  );
}

// ---------------------------------------------------------------------------
// Shelf: shelfId/id aliases, buttons tolerance
// ---------------------------------------------------------------------------

Map<String, Object?> _shelfFixture(String idKey, String idValue) =>
    <String, Object?>{
      idKey: idValue,
      'title': 'Moods',
      'items': <Object?>[
        <String, Object?>{
          'provider_id': 'MPREb_1',
          'plugin_id': _ytm,
          'kind': 'album',
          'title': 'Fresh Album',
          'subtitle': 'Album',
          'artwork_asset': 'media:remote:aa',
        },
      ],
      'buttons': <Object?>[
        <String, Object?>{
          'label': 'Chill',
          'color_argb': 4278190286,
          'browse_id': _categoryBrowseId,
          'params': 'agIQBA_chill',
        },
      ],
    };

void _checkShelves() {
  final sdkId = sdk.ProviderCatalogShelf.fromJson(_shelfFixture('id', 's1'));
  final fltId = flutter.ProviderCatalogShelf.fromJson(_shelfFixture('id', 's1'));
  _same('shelf id', _shelfJson(sdkId), _shelfJson(fltId));
  _expect(sdkId.id == 's1', 'shelf: id spelling parsed (sdk)');
  _expect(fltId.id == 's1', 'shelf: id spelling parsed (flutter)');
  _expect(sdkId.items.length == 1, 'shelf: items parsed');
  _expect(
    sdkId.items.first.artworkAsset == 'media:remote:aa',
    'shelf: item artworkAsset parsed',
  );
  _expect(sdkId.buttons.length == 1, 'shelf: buttons parsed');
  _expect(
    sdkId.buttons.first.browseId == _categoryBrowseId,
    'shelf: button browseId parsed',
  );

  // Wire 1.2 shelfId spelling must parse identically on both copies.
  final sdkShelfId = sdk.ProviderCatalogShelf.fromJson(
    _shelfFixture('shelfId', 's2'),
  );
  final fltShelfId = flutter.ProviderCatalogShelf.fromJson(
    _shelfFixture('shelfId', 's2'),
  );
  _same(
    'shelf shelfId',
    _shelfJson(sdkShelfId),
    _shelfJson(fltShelfId),
  );
  _expect(sdkShelfId.id == 's2', 'shelf: shelfId alias parsed (sdk)');
  _expect(fltShelfId.id == 's2', 'shelf: shelfId alias parsed (flutter)');

  // Both spellings present: the sanitized `id` wins.
  final both = _shelfFixture('id', 's1')..['shelfId'] = 's2';
  _expect(
    sdk.ProviderCatalogShelf.fromJson(both).id == 's1',
    'shelf: id wins over shelfId (sdk)',
  );
  _expect(
    flutter.ProviderCatalogShelf.fromJson(both).id == 's1',
    'shelf: id wins over shelfId (flutter)',
  );

  // Pre-1.2 tolerance: no id, no buttons key.
  final bare = <String, Object?>{'title': 'Quick Picks', 'items': <Object?>[]};
  final sdkBare = sdk.ProviderCatalogShelf.fromJson(bare);
  final fltBare = flutter.ProviderCatalogShelf.fromJson(bare);
  _same('shelf bare', _shelfJson(sdkBare), _shelfJson(fltBare));
  _expect(sdkBare.id == null, 'shelf: absent id stays null (sdk)');
  _expect(fltBare.id == null, 'shelf: absent id stays null (flutter)');
  _expect(sdkBare.buttons.isEmpty, 'shelf: absent buttons default empty');
  _expect(fltBare.buttons.isEmpty, 'shelf: flutter absent buttons empty');
}

// ---------------------------------------------------------------------------
// Explore / Moods & Genres / Category results: plugin_id/pluginId aliases
// ---------------------------------------------------------------------------

Map<String, Object?> _exploreFixture(String pluginKey) => <String, Object?>{
  pluginKey: _ytm,
  'shelves': <Object?>[
    <String, Object?>{
      'shelfId': 'FEmusic_explore',
      'title': 'Moods & genres',
      'items': <Object?>[],
      'buttons': <Object?>[
        <String, Object?>{
          'label': 'Moods & genres',
          'colorArgb': 4278190286,
          'browseId': 'FEmusic_moods_and_genres',
          'params': 'agIQBA',
        },
      ],
    },
  ],
};

void _checkExploreResults() {
  for (final entry in <(String, String)>[
    ('plugin_id', 'snake_case'),
    ('pluginId', 'camelCase'),
  ]) {
    final fixture = _exploreFixture(entry.$1);
    final sdkResult = sdk.ProviderCatalogExploreResult.fromJson(fixture);
    final fltResult = flutter.ProviderCatalogExploreResult.fromJson(fixture);
    final ctx = 'explore ${entry.$2}';
    _expect(sdkResult.pluginId == _ytm, '$ctx: pluginId parsed (sdk)');
    _expect(fltResult.pluginId == _ytm, '$ctx: pluginId parsed (flutter)');
    _expect(
      sdkResult.shelves.first.id == 'FEmusic_explore',
      '$ctx: shelfId alias inside result (sdk)',
    );
    _expect(
      fltResult.shelves.first.buttons.first.label == 'Moods & genres',
      '$ctx: nested button label (flutter)',
    );
    _same(
      ctx,
      <String, Object?>{
        'pluginId': sdkResult.pluginId,
        'shelves': <Object?>[
          for (final s in sdkResult.shelves) _shelfJson(s),
        ],
      },
      <String, Object?>{
        'pluginId': fltResult.pluginId,
        'shelves': <Object?>[
          for (final s in fltResult.shelves) _shelfJson(s),
        ],
      },
    );
  }

  // Lenient top-level pluginId (pre-existing tolerance): absent key -> ''.
  final noPlugin = <String, Object?>{'shelves': <Object?>[]};
  _expect(
    sdk.ProviderCatalogExploreResult.fromJson(noPlugin).pluginId == '',
    'explore: absent plugin id stays empty (sdk)',
  );
  _expect(
    flutter.ProviderCatalogExploreResult.fromJson(noPlugin).pluginId == '',
    'explore: absent plugin id stays empty (flutter)',
  );

  // Moods & Genres with the camelCase alias.
  final moodsFixture = <String, Object?>{
    'pluginId': _ytm,
    'shelves': <Object?>[
      <String, Object?>{
        'title': 'Moods',
        'items': <Object?>[],
        'buttons': <Object?>[
          <String, Object?>{
            'label': 'Chill',
            'browse_id': _categoryBrowseId,
            'params': 'agIQBA_chill',
          },
          <String, Object?>{
            'label': 'Focus',
            'browse_id': _categoryBrowseId,
            'params': 'agIQBA_focus',
          },
        ],
      },
    ],
  };
  final sdkMoods = sdk.ProviderCatalogMoodsGenresResult.fromJson(moodsFixture);
  final fltMoods = flutter.ProviderCatalogMoodsGenresResult.fromJson(
    moodsFixture,
  );
  _expect(sdkMoods.pluginId == _ytm, 'moodsGenres: pluginId alias (sdk)');
  _expect(fltMoods.pluginId == _ytm, 'moodsGenres: pluginId alias (flutter)');
  _expect(
    sdkMoods.shelves.first.buttons.map((b) => b.label).join(',') ==
        'Chill,Focus',
    'moodsGenres: button labels (sdk)',
  );
  _same(
    'moodsGenres',
    <String, Object?>{
      'pluginId': sdkMoods.pluginId,
      'shelves': <Object?>[for (final s in sdkMoods.shelves) _shelfJson(s)],
    },
    <String, Object?>{
      'pluginId': fltMoods.pluginId,
      'shelves': <Object?>[for (final s in fltMoods.shelves) _shelfJson(s)],
    },
  );

  // Category result: both plugin spellings + title + continuation.
  for (final pluginKey in <String>['plugin_id', 'pluginId']) {
    final fixture = <String, Object?>{
      pluginKey: _ytm,
      'title': 'Chill',
      'shelves': <Object?>[],
      'continuation': 'cont_token_1',
    };
    final sdkCategory = sdk.ProviderCatalogCategoryResult.fromJson(fixture);
    final fltCategory = flutter.ProviderCatalogCategoryResult.fromJson(
      fixture,
    );
    final ctx = 'category $pluginKey';
    _expect(sdkCategory.pluginId == _ytm, '$ctx: pluginId (sdk)');
    _expect(fltCategory.pluginId == _ytm, '$ctx: pluginId (flutter)');
    _expect(sdkCategory.title == 'Chill', '$ctx: title (sdk)');
    _expect(fltCategory.title == 'Chill', '$ctx: title (flutter)');
    _expect(
      sdkCategory.continuation == 'cont_token_1',
      '$ctx: continuation (sdk)',
    );
    _expect(
      fltCategory.continuation == 'cont_token_1',
      '$ctx: continuation (flutter)',
    );
  }
}

// ---------------------------------------------------------------------------
// Search / resolve / lyrics-search: plugin_id/pluginId aliases on strict models
// ---------------------------------------------------------------------------

void _checkSearchResolveLyricsSearch() {
  // Strict models require a plugin id under EITHER spelling.
  for (final pluginKey in <String>['plugin_id', 'pluginId']) {
    final fixture = <String, Object?>{
      'query': 'Queen Bohemian Rhapsody',
      pluginKey: _ytm,
      'items': <Object?>[
        <String, Object?>{
          'provider_id': 'BSTsnWoslP4',
          pluginKey: _ytm,
          'kind': 'track',
          'title': 'Bohemian Rhapsody',
          'artists': <Object?>['Queen'],
          'album': 'A Night At The Opera',
          'duration_ms': 354000,
          'artwork_asset': 'media:remote:bb',
        },
      ],
    };
    final sdkResult = sdk.ProviderSearchResult.fromJson(fixture);
    final fltResult = flutter.ProviderSearchResult.fromJson(fixture);
    final ctx = 'search $pluginKey';
    _expect(sdkResult.pluginId == _ytm, '$ctx: result pluginId (sdk)');
    _expect(fltResult.pluginId == _ytm, '$ctx: result pluginId (flutter)');
    _expect(
      sdkResult.items.first.pluginId == _ytm,
      '$ctx: item pluginId alias (sdk)',
    );
    _expect(
      fltResult.items.first.pluginId == _ytm,
      '$ctx: item pluginId alias (flutter)',
    );
    _expect(
      sdkResult.items.first.artists.join(',') == 'Queen',
      '$ctx: artists (sdk)',
    );
    _expect(
      sdkResult.items.first.durationMs == 354000,
      '$ctx: duration_ms (sdk)',
    );
    _same(
      ctx,
      <String, Object?>{
        'query': sdkResult.query,
        'pluginId': sdkResult.pluginId,
        'items': <Object?>[
          for (final i in sdkResult.items) _searchItemJson(i),
        ],
      },
      <String, Object?>{
        'query': fltResult.query,
        'pluginId': fltResult.pluginId,
        'items': <Object?>[
          for (final i in fltResult.items) _searchItemJson(i),
        ],
      },
    );
  }

  // Strict: neither spelling present -> the cast throws on both copies.
  final missingPlugin = <String, Object?>{
    'query': 'q',
    'items': <Object?>[],
  };
  _expectThrows(
    () => sdk.ProviderSearchResult.fromJson(missingPlugin),
    'search: missing plugin id throws (sdk)',
  );
  _expectThrows(
    () => flutter.ProviderSearchResult.fromJson(missingPlugin),
    'search: missing plugin id throws (flutter)',
  );

  // Resolve output with the camelCase alias.
  final streamFixture = <String, Object?>{
    'id': 'BSTsnWoslP4',
    'pluginId': _ytm,
    'stream_count': 2,
    'mime_type': 'audio/mp4',
    'bitrate_kbps': 128,
    'expires_at': 1700000000,
  };
  final sdkStream = sdk.ProviderStreamResult.fromJson(streamFixture);
  final fltStream = flutter.ProviderStreamResult.fromJson(streamFixture);
  _expect(sdkStream.pluginId == _ytm, 'resolve: pluginId alias (sdk)');
  _expect(fltStream.pluginId == _ytm, 'resolve: pluginId alias (flutter)');
  _expect(sdkStream.streamCount == 2, 'resolve: stream_count (sdk)');
  _expect(sdkStream.mimeType == 'audio/mp4', 'resolve: mime_type (sdk)');
  _expect(sdkStream.bitrateKbps == 128, 'resolve: bitrate_kbps (sdk)');
  _expect(
    fltStream.expiresAt == 1700000000,
    'resolve: expires_at (flutter)',
  );
  _same(
    'resolve',
    <String, Object?>{
      'id': sdkStream.id,
      'pluginId': sdkStream.pluginId,
      'streamCount': sdkStream.streamCount,
      'mimeType': sdkStream.mimeType,
      'bitrateKbps': sdkStream.bitrateKbps,
      'expiresAt': sdkStream.expiresAt,
    },
    <String, Object?>{
      'id': fltStream.id,
      'pluginId': fltStream.pluginId,
      'streamCount': fltStream.streamCount,
      'mimeType': fltStream.mimeType,
      'bitrateKbps': fltStream.bitrateKbps,
      'expiresAt': fltStream.expiresAt,
    },
  );

  // Lyrics-search candidate + result with mixed spellings.
  final lyricsSearchFixture = <String, Object?>{
    'query': 'caught in a landslide',
    'plugin_id': _ytm,
    'candidates': <Object?>[
      <String, Object?>{
        'provider_id': 'BSTsnWoslP4',
        'pluginId': _ytm,
        'title': 'Bohemian Rhapsody',
        'artists': <Object?>['Queen'],
        'duration_ms': 354000,
        'isrc': 'GBUM71029604',
        'explicit': false,
        'artwork_asset': 'media:remote:cc',
      },
    ],
  };
  final sdkLs = sdk.ProviderLyricsSearchResult.fromJson(lyricsSearchFixture);
  final fltLs = flutter.ProviderLyricsSearchResult.fromJson(
    lyricsSearchFixture,
  );
  _expect(sdkLs.candidates.first.pluginId == _ytm,
      'lyricsSearch: candidate pluginId alias (sdk)');
  _expect(fltLs.candidates.first.pluginId == _ytm,
      'lyricsSearch: candidate pluginId alias (flutter)');
  _expect(
    sdkLs.candidates.first.isrc == 'GBUM71029604',
    'lyricsSearch: isrc (sdk)',
  );
  _same(
    'lyricsSearch',
    <String, Object?>{
      'query': sdkLs.query,
      'pluginId': sdkLs.pluginId,
      'candidates': <Object?>[
        for (final c in sdkLs.candidates) _lyricsCandidateJson(c),
      ],
    },
    <String, Object?>{
      'query': fltLs.query,
      'pluginId': fltLs.pluginId,
      'candidates': <Object?>[
        for (final c in fltLs.candidates) _lyricsCandidateJson(c),
      ],
    },
  );
}

// ---------------------------------------------------------------------------
// Lyrics: dual camelCase/snake_case key spellings (pre-existing aliases)
// ---------------------------------------------------------------------------

void _checkLyrics() {
  final camel = <String, Object?>{
    'providerId': '19080',
    'trackName': 'Bohemian Rhapsody',
    'artistName': 'Queen',
    'albumName': 'A Night At The Opera',
    'durationMs': 354000,
    'instrumental': false,
    'plainLyrics': 'Is this the real life?',
    'syncedLyrics': '[00:01.00] Is this the real life?',
    'hasWordSync': true,
  };
  final snake = <String, Object?>{
    'provider_id': '19080',
    'track_name': 'Bohemian Rhapsody',
    'artist_name': 'Queen',
    'album_name': 'A Night At The Opera',
    'duration_ms': 354000,
    'instrumental': false,
    'plain_lyrics': 'Is this the real life?',
    'synced_lyrics': '[00:01.00] Is this the real life?',
    'has_word_sync': true,
  };
  Map<String, Object?> lyricsJson(dynamic l) => <String, Object?>{
    'providerId': l.providerId,
    'trackName': l.trackName,
    'artistName': l.artistName,
    'albumName': l.albumName,
    'durationMs': l.durationMs,
    'instrumental': l.instrumental,
    'plainLyrics': l.plainLyrics,
    'syncedLyrics': l.syncedLyrics,
    'hasWordSync': l.hasWordSync,
    'hasSyncedLyrics': l.hasSyncedLyrics,
    'hasPlainLyrics': l.hasPlainLyrics,
  };

  final sdkCamel = sdk.ProviderLyricsResult.fromJson(camel);
  final sdkSnake = sdk.ProviderLyricsResult.fromJson(snake);
  final fltCamel = flutter.ProviderLyricsResult.fromJson(camel);
  final fltSnake = flutter.ProviderLyricsResult.fromJson(snake);
  _same('lyrics camel', lyricsJson(sdkCamel), lyricsJson(fltCamel));
  _same('lyrics snake', lyricsJson(sdkSnake), lyricsJson(fltSnake));
  _same(
    'lyrics spellings agree (sdk)',
    lyricsJson(sdkCamel),
    lyricsJson(sdkSnake),
  );
  _same(
    'lyrics spellings agree (flutter)',
    lyricsJson(fltCamel),
    lyricsJson(fltSnake),
  );
  _expect(sdkCamel.hasSyncedLyrics, 'lyrics: hasSyncedLyrics getter (sdk)');
  _expect(fltCamel.hasPlainLyrics, 'lyrics: hasPlainLyrics getter (flutter)');
  _expect(
    sdkCamel.providerId == '19080' && sdkCamel.trackName == 'Bohemian Rhapsody',
    'lyrics: core fields (sdk)',
  );
}

// ---------------------------------------------------------------------------
// Catalog detail results: plugin_id/pluginId aliases + nested shapes
// ---------------------------------------------------------------------------

void _checkCatalogDetails() {
  final trackFixture = <String, Object?>{
    'provider_id': 'BSTsnWoslP4',
    'pluginId': _ytm,
    'title': 'Bohemian Rhapsody',
    'artists': <Object?>['Queen'],
    'album': 'A Night At The Opera',
    'album_id': 'MPREb_album',
    'track_number': 1,
    'disc_number': 1,
    'duration_ms': 354000,
    'isrc': 'GBUM71029604',
    'explicit': false,
    'artwork_asset': 'media:remote:dd',
  };

  // Home result.
  final homeFixture = <String, Object?>{
    'pluginId': _ytm,
    'shelves': <Object?>[_shelfFixture('id', 'home_shelf')],
    'continuation': 'home_cont',
  };
  final sdkHome = sdk.ProviderCatalogHomeResult.fromJson(homeFixture);
  final fltHome = flutter.ProviderCatalogHomeResult.fromJson(homeFixture);
  _expect(sdkHome.pluginId == _ytm, 'catalogHome: pluginId alias (sdk)');
  _expect(fltHome.pluginId == _ytm, 'catalogHome: pluginId alias (flutter)');
  _expect(
    sdkHome.continuation == 'home_cont',
    'catalogHome: continuation (sdk)',
  );
  _same(
    'catalogHome',
    <String, Object?>{
      'pluginId': sdkHome.pluginId,
      'shelves': <Object?>[for (final s in sdkHome.shelves) _shelfJson(s)],
      'continuation': sdkHome.continuation,
    },
    <String, Object?>{
      'pluginId': fltHome.pluginId,
      'shelves': <Object?>[for (final s in fltHome.shelves) _shelfJson(s)],
      'continuation': fltHome.continuation,
    },
  );

  // Album result with tracks using the camelCase plugin alias.
  final albumFixture = <String, Object?>{
    'provider_id': 'MPREb_album',
    'plugin_id': _ytm,
    'title': 'A Night At The Opera',
    'artists': <Object?>['Queen'],
    'artist_ids': <Object?>['UC_queen'],
    'year': 1975,
    'artwork_asset': 'media:remote:ee',
    'description': 'Fourth studio album',
    'tracks': <Object?>[trackFixture],
  };
  final sdkAlbum = sdk.ProviderCatalogAlbumResult.fromJson(albumFixture);
  final fltAlbum = flutter.ProviderCatalogAlbumResult.fromJson(albumFixture);
  _expect(sdkAlbum.pluginId == _ytm, 'catalogAlbum: pluginId (sdk)');
  _expect(fltAlbum.pluginId == _ytm, 'catalogAlbum: pluginId (flutter)');
  _expect(
    sdkAlbum.tracks.first.pluginId == _ytm,
    'catalogAlbum: track pluginId alias (sdk)',
  );
  _expect(
    fltAlbum.tracks.first.albumId == 'MPREb_album',
    'catalogAlbum: track album_id (flutter)',
  );
  _expect(sdkAlbum.artistIds.join(',') == 'UC_queen',
      'catalogAlbum: artist_ids (sdk)');
  _expect(sdkAlbum.year == 1975, 'catalogAlbum: year (sdk)');
  _same(
    'catalogAlbum',
    <String, Object?>{
      'providerId': sdkAlbum.providerId,
      'pluginId': sdkAlbum.pluginId,
      'title': sdkAlbum.title,
      'artists': sdkAlbum.artists,
      'artistIds': sdkAlbum.artistIds,
      'year': sdkAlbum.year,
      'artworkAsset': sdkAlbum.artworkAsset,
      'description': sdkAlbum.description,
      'tracks': <Object?>[for (final t in sdkAlbum.tracks) _trackJson(t)],
    },
    <String, Object?>{
      'providerId': fltAlbum.providerId,
      'pluginId': fltAlbum.pluginId,
      'title': fltAlbum.title,
      'artists': fltAlbum.artists,
      'artistIds': fltAlbum.artistIds,
      'year': fltAlbum.year,
      'artworkAsset': fltAlbum.artworkAsset,
      'description': fltAlbum.description,
      'tracks': <Object?>[for (final t in fltAlbum.tracks) _trackJson(t)],
    },
  );

  // Artist result.
  final artistFixture = <String, Object?>{
    'provider_id': 'UC_queen',
    'pluginId': _ytm,
    'name': 'Queen',
    'artwork_asset': 'media:remote:ff',
    'top_tracks': <Object?>[trackFixture],
    'shelves': <Object?>[_shelfFixture('shelfId', 'artist_shelf')],
  };
  final sdkArtist = sdk.ProviderCatalogArtistResult.fromJson(artistFixture);
  final fltArtist = flutter.ProviderCatalogArtistResult.fromJson(
    artistFixture,
  );
  _expect(sdkArtist.pluginId == _ytm, 'catalogArtist: pluginId alias (sdk)');
  _expect(fltArtist.pluginId == _ytm, 'catalogArtist: pluginId (flutter)');
  _expect(
    sdkArtist.shelves.first.id == 'artist_shelf',
    'catalogArtist: shelfId alias (sdk)',
  );
  _expect(
    fltArtist.topTracks.first.trackNumber == 1,
    'catalogArtist: top track number (flutter)',
  );
  _same(
    'catalogArtist',
    <String, Object?>{
      'providerId': sdkArtist.providerId,
      'pluginId': sdkArtist.pluginId,
      'name': sdkArtist.name,
      'topTracks': <Object?>[
        for (final t in sdkArtist.topTracks) _trackJson(t),
      ],
      'shelves': <Object?>[
        for (final s in sdkArtist.shelves) _shelfJson(s),
      ],
    },
    <String, Object?>{
      'providerId': fltArtist.providerId,
      'pluginId': fltArtist.pluginId,
      'name': fltArtist.name,
      'topTracks': <Object?>[
        for (final t in fltArtist.topTracks) _trackJson(t),
      ],
      'shelves': <Object?>[
        for (final s in fltArtist.shelves) _shelfJson(s),
      ],
    },
  );

  // Playlist result.
  final playlistFixture = <String, Object?>{
    'provider_id': 'VLPL_chill',
    'plugin_id': _ytm,
    'title': 'Perfect Chill',
    'author': 'Vehicoule',
    'track_count': 42,
    'tracks': <Object?>[trackFixture],
    'continuation': 'pl_cont',
  };
  final sdkPl = sdk.ProviderCatalogPlaylistResult.fromJson(playlistFixture);
  final fltPl = flutter.ProviderCatalogPlaylistResult.fromJson(
    playlistFixture,
  );
  _expect(sdkPl.pluginId == _ytm, 'catalogPlaylist: pluginId (sdk)');
  _expect(fltPl.pluginId == _ytm, 'catalogPlaylist: pluginId (flutter)');
  _expect(sdkPl.trackCount == 42, 'catalogPlaylist: track_count (sdk)');
  _expect(fltPl.author == 'Vehicoule', 'catalogPlaylist: author (flutter)');
  _same(
    'catalogPlaylist',
    <String, Object?>{
      'providerId': sdkPl.providerId,
      'pluginId': sdkPl.pluginId,
      'title': sdkPl.title,
      'author': sdkPl.author,
      'trackCount': sdkPl.trackCount,
      'tracks': <Object?>[for (final t in sdkPl.tracks) _trackJson(t)],
      'continuation': sdkPl.continuation,
    },
    <String, Object?>{
      'providerId': fltPl.providerId,
      'pluginId': fltPl.pluginId,
      'title': fltPl.title,
      'author': fltPl.author,
      'trackCount': fltPl.trackCount,
      'tracks': <Object?>[for (final t in fltPl.tracks) _trackJson(t)],
      'continuation': fltPl.continuation,
    },
  );
}

// ---------------------------------------------------------------------------
// Status snapshot
// ---------------------------------------------------------------------------

void _checkStatus() {
  final fixture = <String, Object?>{
    'live_mode': false,
    'plugins': <Object?>[
      <String, Object?>{
        'id': _ytm,
        'name': 'YouTube Music',
        'version': '0.4.1',
        'installed': true,
        'active': true,
        'capabilities': <Object?>['search', 'catalog-explore'],
        'cooldown_ms': 1500,
      },
      <String, Object?>{
        'id': _lrclib,
        'name': 'LRCLIB',
        'version': '0.3.0',
        'installed': true,
        'active': false,
        'capabilities': <Object?>['lyrics'],
      },
    ],
  };
  final sdkStatus = sdk.ProviderStatus.fromJson(fixture);
  final fltStatus = flutter.ProviderStatus.fromJson(fixture);
  _expect(!sdkStatus.liveMode, 'status: live_mode (sdk)');
  _expect(!fltStatus.liveMode, 'status: live_mode (flutter)');
  _expect(sdkStatus.plugins.length == 2, 'status: plugin count (sdk)');
  final sdkYtm = sdkStatus.pluginById(_ytm);
  final fltYtm = fltStatus.pluginById(_ytm);
  _expect(sdkYtm != null && sdkYtm.active, 'status: pluginById (sdk)');
  _expect(fltYtm != null && fltYtm.active, 'status: pluginById (flutter)');
  _expect(sdkYtm!.cooldownMs == 1500, 'status: cooldown_ms (sdk)');
  _expect(
    sdkYtm.capabilities.join(',') == 'search,catalog-explore',
    'status: capabilities (sdk)',
  );
  _expect(
    fltStatus.pluginById(_lrclib)!.cooldownMs == 0,
    'status: absent cooldown_ms defaults to 0 (flutter)',
  );
  _expect(
    sdkStatus.pluginById('org.vehicoule.unknown') == null,
    'status: unknown pluginById returns null (sdk)',
  );
  _same(
    'status',
    <String, Object?>{
      'liveMode': sdkStatus.liveMode,
      'plugins': <Object?>[
        for (final p in sdkStatus.plugins) _pluginStatusJson(p),
      ],
    },
    <String, Object?>{
      'liveMode': fltStatus.liveMode,
      'plugins': <Object?>[
        for (final p in fltStatus.plugins) _pluginStatusJson(p),
      ],
    },
  );
}

// ---------------------------------------------------------------------------
// Typed error metadata: kept, formatted, and identical across copies
// ---------------------------------------------------------------------------

void _checkExceptions() {
  // Constants and code descriptions agree across copies.
  _expect(
    sdk.ProviderHost.ytmPluginId == flutter.ProviderHost.ytmPluginId &&
        sdk.ProviderHost.ytmPluginId == _ytm,
    'constants: ytmPluginId agrees',
  );
  _expect(
    sdk.ProviderHost.lrclibPluginId == flutter.ProviderHost.lrclibPluginId &&
        sdk.ProviderHost.lrclibPluginId == _lrclib,
    'constants: lrclibPluginId agrees',
  );
  _expect(
    sdk.ProviderHostException.describeCode(-7) ==
        flutter.ProviderHostException.describeCode(-7),
    'describeCode agrees across copies',
  );
  _expect(
    sdk.ProviderHostException.describeCode(-15) == 'egress policy denied',
    'describeCode maps policyDenied',
  );

  // Full typed metadata is preserved in toString on both copies.
  final sdkError = sdk.ProviderHostException(
    sdk.ProviderHostException.rateLimited,
    'search',
    'upstream rate limited',
    'HTTP_429',
    1500,
    'rate_limited',
  );
  final fltError = flutter.ProviderHostException(
    flutter.ProviderHostException.rateLimited,
    'search',
    'upstream rate limited',
    'HTTP_429',
    1500,
    'rate_limited',
  );
  _expect(
    sdkError.toString() == fltError.toString(),
    'toString agrees across copies: $sdkError',
  );
  _expect(
    sdkError.toString().contains('errorCode=rate_limited'),
    'toString keeps errorCode metadata',
  );
  _expect(
    sdkError.toString().contains('providerCode=HTTP_429'),
    'toString keeps providerCode metadata',
  );
  _expect(
    sdkError.toString().contains('retryAfterMs=1500'),
    'toString keeps retryAfterMs metadata',
  );
  _expect(sdkError.isRateLimited, 'isRateLimited getter (sdk)');
  _expect(fltError.isRateLimited, 'isRateLimited getter (flutter)');
  _expect(
    sdkError.code == sdk.ProviderHostException.rateLimited &&
        fltError.code == flutter.ProviderHostException.rateLimited,
    'error codes agree across copies',
  );

  // Without metadata the string stays the plain description on both copies.
  final sdkPlain = sdk.ProviderHostException(
    sdk.ProviderHostException.notActive,
    'search',
  );
  final fltPlain = flutter.ProviderHostException(
    flutter.ProviderHostException.notActive,
    'search',
  );
  _expect(
    sdkPlain.toString() == fltPlain.toString(),
    'plain toString agrees across copies',
  );
  _expect(
    sdkPlain.toString() ==
        'ProviderHostException(search, code=-7): plugin is not active',
    'plain toString has no metadata suffix: ${sdkPlain.toString()}',
  );
  _expect(sdkPlain.isNotActive, 'isNotActive getter (sdk)');
  _expect(fltPlain.providerCode == null, 'absent providerCode stays null');
  _expect(fltPlain.retryAfterMs == null, 'absent retryAfterMs stays null');
  _expect(fltPlain.errorCode == null, 'absent errorCode stays null');
}

// ---------------------------------------------------------------------------
// Blank category params are rejected locally on both copies
// ---------------------------------------------------------------------------

void _checkCategoryParams() {
  // Valid tokens pass through unchanged (the host receives the raw token).
  _expect(
    sdk.ProviderHost.requireCategoryParams('agIQBA') == 'agIQBA',
    'requireCategoryParams: valid token returned (sdk)',
  );
  _expect(
    flutter.ProviderHost.requireCategoryParams('agIQBA') == 'agIQBA',
    'requireCategoryParams: valid token returned (flutter)',
  );
  _expect(
    sdk.ProviderHost.requireCategoryParams('  agIQBA  ') == '  agIQBA  ',
    'requireCategoryParams: non-blank token passed through raw (sdk)',
  );

  // Blank tokens (empty or whitespace-only) throw invalidArgs locally,
  // mirroring the host-side guard in catalog_category_impl (EXPLORE-1.2 §5.3).
  for (final entry in <(String, String)>[
    ('empty', ''),
    ('spaces', '   '),
    ('whitespace', '\t\n '),
  ]) {
    _expectHostException(
      () => sdk.ProviderHost.requireCategoryParams(entry.$2),
      'requireCategoryParams ${entry.$1} (sdk)',
      expectedCode: sdk.ProviderHostException.invalidArgs,
      expectedOperation: 'catalogCategory',
    );
    _expectHostException(
      () => flutter.ProviderHost.requireCategoryParams(entry.$2),
      'requireCategoryParams ${entry.$1} (flutter)',
      expectedCode: flutter.ProviderHostException.invalidArgs,
      expectedOperation: 'catalogCategory',
    );
  }
}

void main() {
  _checkNavButtons();
  _checkShelves();
  _checkExploreResults();
  _checkSearchResolveLyricsSearch();
  _checkLyrics();
  _checkCatalogDetails();
  _checkStatus();
  _checkExceptions();
  _checkCategoryParams();

  if (_failures.isEmpty) {
    stdout.writeln(
      'PASS provider shapes: $_checks checks against both client copies '
      '(sdk/provider_client.dart + flutter blood_provider_client.dart)',
    );
    return;
  }
  stderr.writeln('FAIL provider shapes: ${_failures.length}/$_checks checks:');
  for (final failure in _failures) {
    stderr.writeln('  - $failure');
  }
  exit(1);
}
