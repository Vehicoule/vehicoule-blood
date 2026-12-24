import 'dart:async';
import 'dart:convert';

import 'wire.dart';

/// Sends one encoded v1 command and returns the raw response lines produced
/// for that request: exactly one reply (a result or an error envelope)
/// alongside zero or more events.
///
/// The transport is injected so the client stays pure Dart and reproducible
/// against a controlled fake. Lines may arrive late; the client drops lines
/// for requests that were retired or timed out.
typedef BridgeExchange = Future<List<String>> Function(String command);

const Duration _defaultTimeout = Duration(seconds: 10);

final BigInt _maxU64 = BigInt.parse('18446744073709551615');

const Set<String> _itemKinds = <String>{'track', 'album', 'video', 'book'};
const Set<String> _repeatModes = <String>{'off', 'all', 'one'};
const Set<String> _themes = <String>{'system', 'zinc', 'graphite'};
const Set<String> _downloadStartValueKeys = <String>{
  'job',
  'source_id',
  'attempt',
  'phase',
};
const Set<String> _downloadPauseValueKeys = <String>{'job', 'phase', 'attempt'};
const Set<String> _downloadJobPhaseValueKeys = <String>{'job', 'phase'};
const Set<String> _downloadPumpValueKeys = <String>{
  'job',
  'phase',
  'bytes',
  'error',
};
const Set<String> _downloadPumpValueRequired = <String>{'job', 'phase', 'bytes'};
const Set<String> _downloadRestoreValueKeys = <String>{
  'job',
  'source_id',
  'phase',
};
const Set<String> _downloadListValueKeys = <String>{
  'revision',
  'total',
  'has_more',
  'rows',
};
const Set<String> _downloadRowKeys = <String>{
  'job',
  'source_id',
  'item',
  'phase',
  'bytes',
  'attempt',
  'error',
};
const Set<String> _downloadRowRequired = <String>{
  'job',
  'source_id',
  'item',
  'phase',
  'bytes',
};
const Set<String> _downloadStartedTransition = <String>{'started'};
const Set<String> _downloadCancelledTransition = <String>{'cancelled'};
const Set<String> _downloadRevokedTransition = <String>{'revoked'};
const Set<String> _downloadPublishedTransition = <String>{'published'};
const Set<String> _downloadPumpTransitions = <String>{'published', 'failed'};
const Set<String> _localFileBeginValueKeys = <String>{
  'file_id',
  'verification',
};
const Set<String> _localFileLinkedValueKeys = <String>{'file_id', 'linked'};
const Set<String> _localFileIdValueKeys = <String>{'file_id'};
const Set<String> _localFileListValueKeys = <String>{
  'revision',
  'total',
  'has_more',
  'rows',
};
const Set<String> _localFileRowKeys = <String>{'file_id', 'item'};

/// Base class for every failure reported by [BridgeClient].
class BridgeException implements Exception {
  BridgeException(this.message);

  final String message;

  @override
  String toString() => '$runtimeType: $message';
}

/// The host sent a malformed or uncorrelated response line.
class BridgeProtocolException extends BridgeException {
  BridgeProtocolException(super.message);
}

/// The host refused a request, e.g. `stale_client`. Re-attach and retry.
class BridgeRefusedException extends BridgeException {
  BridgeRefusedException(this.refusal) : super('request refused: $refusal');

  final String refusal;
}

/// The host failed a request, e.g. `not_running`.
class BridgeFailedException extends BridgeException {
  BridgeFailedException(this.code) : super('request failed: $code');

  final String code;
}

/// The host answered a protocol-level `error` envelope.
class BridgeErrorException extends BridgeException {
  BridgeErrorException(this.code, this.id)
    : super('protocol error $code (request $id)');

  final String code;

  /// The request id carried by the error, null when unrecoverable.
  final String? id;
}

/// The injected transport itself failed.
class BridgeTransportException extends BridgeException {
  BridgeTransportException(this.cause) : super('transport failed: $cause');

  final Object cause;
}

/// A pending request or attach was retired by [BridgeClient.reconnect],
/// [BridgeClient.detach] or a newer [BridgeClient.attach]. The operation
/// fails and its response is never applied.
class BridgeRetiredException extends BridgeException {
  BridgeRetiredException(super.message);
}

/// A monotonic request-id source shared by several [BridgeClient]s
/// multiplexed onto one host session.
///
/// The host refuses any command whose id does not increase past every id
/// previously seen on the session, so clients sharing one session must draw
/// request ids from a single counter; independent per-client counters would
/// collide and be refused as `duplicate_request`.
class BridgeIdCounter {
  BigInt _next = BigInt.one;

  /// Returns the next request id, strictly increasing across every client
  /// sharing this counter.
  BigInt take() {
    final id = _next;
    _next = _next + BigInt.one;
    return id;
  }
}

/// A library item identity as carried on the wire.
class ItemRef {
  ItemRef(this.kind, this.id) {
    if (!_itemKinds.contains(kind)) {
      throw ArgumentError.value(kind, 'kind', 'unsupported item kind');
    }
    _validateU64(id, 'id');
  }

  /// One of `track`, `album`, `video` or `book`.
  final String kind;

  /// Canonical unsigned 64-bit decimal string.
  final String id;

  @override
  String toString() => '$kind:$id';
}

/// A playback load identity.
class LoadRef {
  LoadRef(this.session, this.serial) {
    _validateU64(session, 'session');
    _validateU64(serial, 'serial');
  }

  final String session;
  final String serial;

  @override
  bool operator ==(Object other) =>
      other is LoadRef && session == other.session && serial == other.serial;

  @override
  int get hashCode => Object.hash(session, serial);

  @override
  String toString() => '$session:$serial';
}

/// Active playback reported by an attach snapshot.
class ActivePlayback {
  ActivePlayback(this.load, this.positionMs) {
    _validateU64(positionMs, 'positionMs');
  }

  final LoadRef load;
  final String positionMs;
}

/// Snapshot returned by a successful attach.
class AttachSnapshot {
  AttachSnapshot({
    required this.session,
    required this.generation,
    required this.active,
    required this.playing,
    required this.favorite,
  });

  /// The attached client session, equal to the connection session.
  final String session;

  /// The attached client generation; later client-scoped commands carry it.
  final String generation;

  final ActivePlayback? active;
  final ItemRef? playing;
  final bool favorite;
}

/// Outcome of a `favorite.set` request.
class FavoriteResult {
  const FavoriteResult({required this.changed, this.item});

  /// Whether the favorite flag actually changed.
  final bool changed;

  /// The changed item; null for a no-op.
  final ItemRef? item;
}

/// Outcome of a `save.set` request.
class SaveResult {
  const SaveResult({required this.changed, this.item, this.saved});

  /// Whether the saved flag actually changed.
  final bool changed;

  /// The changed item; null for a no-op.
  final ItemRef? item;

  /// The applied saved flag; null for a no-op.
  final bool? saved;
}

/// Outcome of a playback transport request (`playback.play`,
/// `playback.pause`, `playback.next`, `playback.previous`, `playback.ended`).
class PlaybackResult {
  const PlaybackResult({required this.changed, this.playing, this.active});

  /// Whether the host applied a playback transition; false for a boundary
  /// no-op (`playback.next` / `playback.previous` at the queue edge) or an
  /// ignored `playback.ended`.
  final bool changed;

  /// The now-playing item; null when playback stopped or for a no-op.
  final ItemRef? playing;

  /// The active load and position; null when playback stopped or for a no-op.
  final ActivePlayback? active;
}

/// Outcome of a `seek` request.
class SeekResult {
  const SeekResult({
    required this.load,
    required this.targetMs,
    required this.serial,
    required this.confirmed,
  });

  final LoadRef load;
  final String targetMs;
  final String serial;

  /// Whether a matching `position` event carrying [serial] arrived with the reply.
  final bool confirmed;
}

/// Outcome of a `position` request.
class PositionResult {
  const PositionResult({required this.changed, this.load});

  /// Whether the active position changed.
  final bool changed;

  /// The changed load; null for a superseded or no-op sample.
  final LoadRef? load;
}

/// One queue occurrence row returned by `queue.list`.
class QueueRow {
  QueueRow({required this.entry, required this.trackId}) {
    _validateU64(trackId, 'trackId');
  }

  /// Unique occurrence identity in the queue (session + serial).
  final LoadRef entry;

  /// Canonical unsigned 64-bit decimal track recording id.
  final String trackId;

  @override
  bool operator ==(Object other) =>
      other is QueueRow && entry == other.entry && trackId == other.trackId;

  @override
  int get hashCode => Object.hash(entry, trackId);

  @override
  String toString() => 'QueueRow($entry, track:$trackId)';
}

/// Outcome of a `queue.list` request.
class QueueListResult {
  QueueListResult({
    required List<QueueRow> entries,
    required this.selected,
    required this.active,
    this.shuffle,
    this.repeat,
  }) : entries = List<QueueRow>.unmodifiable(entries) {
    if (repeat != null && !_repeatModes.contains(repeat)) {
      throw ArgumentError.value(repeat, 'repeat', 'unsupported repeat mode');
    }
  }

  /// Every queue occurrence in playback order.
  final List<QueueRow> entries;

  /// The currently selected queue occurrence, if any.
  final LoadRef? selected;

  /// The active playback load and position, if playing.
  final ActivePlayback? active;

  /// The effective shuffle flag; null when the reply carried no queue modes
  /// (the request omitted `includeMode` or the host predates them).
  final bool? shuffle;

  /// The effective repeat mode (`off`, `all`, or `one`); null when the reply
  /// carried no queue modes.
  final String? repeat;
}

/// One bounded page of queue occurrences returned by `queue.page`.
class QueuePageResult {
  QueuePageResult({
    required this.revision,
    required this.total,
    required this.hasMore,
    required List<QueueRow> rows,
    required this.selected,
    required this.active,
    this.shuffle,
    this.repeat,
  }) : rows = List<QueueRow>.unmodifiable(rows) {
    _validateU64(revision, 'revision');
    _validateU64(total, 'total');
    if (repeat != null && !_repeatModes.contains(repeat)) {
      throw ArgumentError.value(repeat, 'repeat', 'unsupported repeat mode');
    }
  }

  /// Stable queue snapshot revision for continuation fencing.
  final String revision;

  /// Total queue occurrence count as a canonical unsigned 64-bit string.
  final String total;

  /// Whether additional occurrences follow this bounded page.
  final bool hasMore;

  /// Bounded page rows in stable queue order.
  final List<QueueRow> rows;

  /// The currently selected queue occurrence, if any.
  final LoadRef? selected;

  /// The active playback load and position, if playing.
  final ActivePlayback? active;

  /// The effective shuffle flag; null when the request omitted `includeMode`.
  final bool? shuffle;

  /// The effective repeat mode; null when the request omitted `includeMode`.
  final String? repeat;
}

/// Outcome of a `queue.enqueue` request.
class QueueEnqueueResult {
  QueueEnqueueResult({
    required this.entry,
    required this.trackId,
    required this.queueLen,
  }) {
    _validateU64(trackId, 'trackId');
    _validateU64(queueLen, 'queueLen');
  }

  /// The newly minted queue occurrence identity.
  final LoadRef entry;

  /// Canonical unsigned 64-bit decimal track recording id.
  final String trackId;

  /// Resulting queue length as a canonical unsigned 64-bit decimal string.
  final String queueLen;
}

/// Outcome of a `queue.remove` request.
class QueueRemoveResult {
  QueueRemoveResult({required this.changed, this.entry, this.queueLen}) {
    if (queueLen != null) _validateU64(queueLen!, 'queueLen');
  }

  /// Whether the queue occurrence was removed; false for a no-op reply.
  final bool changed;

  /// The removed queue occurrence identity; null for a no-op.
  final LoadRef? entry;

  /// Resulting queue length as a canonical unsigned 64-bit decimal string;
  /// null for a no-op.
  final String? queueLen;
}

/// One saved item row returned by `library.saved_page`.
class SavedRow {
  const SavedRow({required this.item, required this.favorite});

  final ItemRef item;
  final bool favorite;

  @override
  bool operator ==(Object other) =>
      other is SavedRow &&
      item.kind == other.item.kind &&
      item.id == other.item.id &&
      favorite == other.favorite;

  @override
  int get hashCode => Object.hash(item.kind, item.id, favorite);

  @override
  String toString() => 'SavedRow($item, favorite:$favorite)';
}

/// Outcome of a `library.saved_page` request.
class SavedPageResult {
  SavedPageResult({
    required this.revision,
    required this.total,
    required this.hasMore,
    required List<SavedRow> rows,
  }) : rows = List<SavedRow>.unmodifiable(rows) {
    _validateU64(revision, 'revision');
    _validateU64(total, 'total');
  }

  /// Canonical library revision generation string for continuation fencing.
  final String revision;

  /// Total saved item count as a canonical unsigned 64-bit decimal string.
  final String total;

  /// Whether additional saved items follow this bounded page.
  final bool hasMore;

  /// Bounded page rows in stable library order.
  final List<SavedRow> rows;
}

/// Outcome of a `queue.move` request.
class QueueMoveResult {
  const QueueMoveResult({required this.changed, this.entry, this.before});

  /// Whether the queue order changed; false for a no-op move.
  final bool changed;

  /// The moved queue occurrence identity; null for a no-op.
  final LoadRef? entry;

  /// The anchor occurrence before which [entry] was placed, or null when moved
  /// to the end of the queue (or on no-op).
  final LoadRef? before;
}

/// Outcome of a `queue.mode` request.
class QueueModeResult {
  QueueModeResult({required this.changed, this.shuffle, this.repeat}) {
    if (repeat != null && !_repeatModes.contains(repeat)) {
      throw ArgumentError.value(repeat, 'repeat', 'unsupported repeat mode');
    }
  }

  /// Whether shuffle or repeat mode changed; false for a no-op.
  final bool changed;

  /// Effective shuffle flag; null for a no-op.
  final bool? shuffle;

  /// Effective repeat mode (`off`, `all`, or `one`); null for a no-op.
  final String? repeat;
}

/// One playlist summary row returned by `playlist.list`.
class PlaylistSummary {
  PlaylistSummary({
    required this.id,
    required this.name,
    required this.revision,
    required this.count,
  }) {
    _validateU64(id, 'id');
    _validateU64(revision, 'revision');
    _validateU64(count, 'count');
  }

  final String id;
  final String name;
  final String revision;
  final String count;

  @override
  bool operator ==(Object other) =>
      other is PlaylistSummary &&
      id == other.id &&
      name == other.name &&
      revision == other.revision &&
      count == other.count;

  @override
  int get hashCode => Object.hash(id, name, revision, count);

  @override
  String toString() =>
      'PlaylistSummary($id, "$name", rev:$revision, count:$count)';
}

/// Outcome of a `playlist.list` request.
class PlaylistListResult {
  PlaylistListResult({required List<PlaylistSummary> playlists})
    : playlists = List<PlaylistSummary>.unmodifiable(playlists);

  final List<PlaylistSummary> playlists;
}

/// One bounded page of playlist summaries returned by
/// `playlist.directory_page`.
class PlaylistDirectoryPageResult {
  PlaylistDirectoryPageResult({
    required this.revision,
    required this.total,
    required this.hasMore,
    required List<PlaylistSummary> rows,
  }) : rows = List<PlaylistSummary>.unmodifiable(rows) {
    _validateU64(revision, 'revision');
    _validateU64(total, 'total');
  }

  /// Stable playlist directory revision for continuation fencing.
  final String revision;

  /// Total playlist count as a canonical unsigned 64-bit decimal string.
  final String total;

  /// Whether additional playlists follow this bounded page.
  final bool hasMore;

  /// Bounded page rows in stable directory order.
  final List<PlaylistSummary> rows;
}

/// Outcome of a `playlist.page` request.
class PlaylistPageResult {
  PlaylistPageResult({
    required List<QueueRow> rows,
    required this.total,
    required this.hasMore,
  }) : rows = List<QueueRow>.unmodifiable(rows) {
    _validateU64(total, 'total');
  }

  final List<QueueRow> rows;
  final String total;
  final bool hasMore;
}

/// Outcome of a `playlist.create` request.
class PlaylistCreateResult {
  PlaylistCreateResult({
    required this.playlist,
    required this.name,
    required this.revision,
  }) {
    _validateU64(playlist, 'playlist');
    _validateU64(revision, 'revision');
  }

  final String playlist;
  final String name;
  final String revision;
}

/// Outcome of a `playlist.rename` request.
class PlaylistRenameResult {
  PlaylistRenameResult({
    required this.changed,
    this.playlist,
    this.name,
    this.revision,
  }) {
    if (playlist != null) _validateU64(playlist!, 'playlist');
    if (revision != null) _validateU64(revision!, 'revision');
  }

  final bool changed;
  final String? playlist;
  final String? name;
  final String? revision;
}

/// Outcome of a `playlist.add` request.
class PlaylistAddResult {
  PlaylistAddResult({
    required this.playlist,
    required this.entry,
    required this.trackId,
    required this.revision,
  }) {
    _validateU64(playlist, 'playlist');
    _validateU64(trackId, 'trackId');
    _validateU64(revision, 'revision');
  }

  final String playlist;
  final LoadRef entry;
  final String trackId;
  final String revision;
}

/// Outcome of a `playlist.remove` request.
class PlaylistRemoveResult {
  PlaylistRemoveResult({
    required this.playlist,
    required this.entry,
    required this.revision,
  }) {
    _validateU64(playlist, 'playlist');
    _validateU64(revision, 'revision');
  }

  final String playlist;
  final LoadRef entry;
  final String revision;
}

/// Outcome of a `playlist.move` request.
class PlaylistMoveResult {
  PlaylistMoveResult({
    required this.changed,
    this.playlist,
    this.entry,
    this.before,
    this.revision,
  }) {
    if (playlist != null) _validateU64(playlist!, 'playlist');
    if (revision != null) _validateU64(revision!, 'revision');
  }

  final bool changed;
  final String? playlist;
  final LoadRef? entry;
  final LoadRef? before;
  final String? revision;
}

/// One bookmark row returned by `bookmark.list`.
class BookmarkRow {
  BookmarkRow({
    required this.id,
    required this.name,
    required this.edition,
    required this.kind,
    this.section,
    this.offset,
    this.page,
    this.layout,
  }) {
    _validateU64(id, 'id');
    _validateU64(edition, 'edition');
    if (kind == 'passage') {
      if (section == null || offset == null || page != null || layout != null) {
        throw ArgumentError('passage bookmark requires section and offset only');
      }
      _validateU64(section!, 'section');
      _validateU64(offset!, 'offset');
    } else if (kind == 'page') {
      if (page == null || section != null || offset != null) {
        throw ArgumentError('page bookmark requires page only');
      }
      _validateU64(page!, 'page');
      if (layout != null) {
        _validateU64(layout!, 'layout');
        if (layout == '0') {
          throw ArgumentError.value(
            layout,
            'layout',
            'must be nonzero; an absent layout means layout zero',
          );
        }
      }
    } else {
      throw ArgumentError.value(kind, 'kind', 'unsupported bookmark kind');
    }
  }

  final String id;
  final String name;
  final String edition;
  final String kind;
  final String? section;
  final String? offset;
  final String? page;

  /// The fixed-layout id of a page bookmark; null means layout zero (the
  /// default layout, omitted on the wire). Always null for a passage.
  final String? layout;

  bool get isPassage => kind == 'passage';
  bool get isPage => kind == 'page';

  @override
  bool operator ==(Object other) =>
      other is BookmarkRow &&
      id == other.id &&
      name == other.name &&
      edition == other.edition &&
      kind == other.kind &&
      section == other.section &&
      offset == other.offset &&
      page == other.page &&
      layout == other.layout;

  @override
  int get hashCode =>
      Object.hash(id, name, edition, kind, section, offset, page, layout);

  @override
  String toString() => isPassage
      ? 'BookmarkRow($id, "$name", ed:$edition, passage:$section:$offset)'
      : 'BookmarkRow($id, "$name", ed:$edition, page:$page${layout == null ? '' : ', layout:$layout'})';
}

/// Outcome of a `bookmark.list` request.
class BookmarkListResult {
  BookmarkListResult({required List<BookmarkRow> bookmarks})
    : bookmarks = List<BookmarkRow>.unmodifiable(bookmarks);

  final List<BookmarkRow> bookmarks;
}

/// One bounded page of bookmark rows returned by `bookmark.page`.
class BookmarkPageResult {
  BookmarkPageResult({
    required this.revision,
    required this.total,
    required this.hasMore,
    required List<BookmarkRow> rows,
  }) : rows = List<BookmarkRow>.unmodifiable(rows) {
    _validateU64(revision, 'revision');
    _validateU64(total, 'total');
  }

  /// Stable bookmark revision for continuation fencing.
  final String revision;

  /// Total matching bookmark count as a canonical unsigned 64-bit string.
  final String total;

  /// Whether additional bookmarks follow this bounded page.
  final bool hasMore;

  /// Bounded page rows in stable insertion order.
  final List<BookmarkRow> rows;
}

/// Outcome of a `bookmark.add` request.
class BookmarkAddResult {
  BookmarkAddResult({
    required this.id,
    required this.name,
    required this.edition,
  }) {
    _validateU64(id, 'id');
    _validateU64(edition, 'edition');
  }

  final String id;
  final String name;
  final String edition;
}

/// Outcome of a `bookmark.remove` request.
class BookmarkRemoveResult {
  BookmarkRemoveResult({required this.changed, this.id}) {
    if (id != null) _validateU64(id!, 'id');
  }

  final bool changed;
  final String? id;
}

/// Effective device settings snapshot returned by `settings.get` and
/// `settings.set`.
class SettingsSnapshot {
  SettingsSnapshot({
    required this.language,
    required this.theme,
    required this.region,
    required List<String> disabledProviders,
  }) : disabledProviders = List<String>.unmodifiable(disabledProviders) {
    if (!_themes.contains(theme)) {
      throw ArgumentError.value(theme, 'theme', 'unsupported theme');
    }
    for (final id in this.disabledProviders) {
      _validateU64(id, 'disabledProviders');
    }
  }

  final String language;
  final String theme;
  final String region;
  final List<String> disabledProviders;

  @override
  bool operator ==(Object other) {
    if (other is! SettingsSnapshot) return false;
    if (language != other.language ||
        theme != other.theme ||
        region != other.region ||
        disabledProviders.length != other.disabledProviders.length) {
      return false;
    }
    for (var i = 0; i < disabledProviders.length; i++) {
      if (disabledProviders[i] != other.disabledProviders[i]) return false;
    }
    return true;
  }

  @override
  int get hashCode => Object.hash(
    language,
    theme,
    region,
    Object.hashAll(disabledProviders),
  );

  @override
  String toString() =>
      'SettingsSnapshot(lang:$language, theme:$theme, region:$region, disabled:$disabledProviders)';
}

/// Outcome of a `settings.set` request.
class SettingsSetResult {
  const SettingsSetResult({required this.changed, this.settings});

  /// Whether any setting actually changed; false for a no-op update.
  final bool changed;

  /// Effective settings snapshot after the change; null for a no-op.
  final SettingsSnapshot? settings;
}

/// The lifecycle phase of a download job as carried on the wire by the
/// `download.*` ops (app/wire_downloads.blood).
abstract final class DownloadPhase {
  static const String idle = 'idle';
  static const String active = 'active';
  static const String paused = 'paused';
  static const String verifying = 'verifying';
  static const String published = 'published';
  static const String cancelled = 'cancelled';
  static const String failed = 'failed';
  static const String revoked = 'revoked';

  /// Every phase name a download result value or list row may carry.
  static const Set<String> values = <String>{
    idle,
    active,
    paused,
    verifying,
    published,
    cancelled,
    failed,
    revoked,
  };
}

/// The failure names a download job can carry on the wire.
abstract final class DownloadErrors {
  static const String cancelled = 'cancelled';
  static const String revoked = 'revoked';
  static const String identityMismatch = 'identity_mismatch';
  static const String corrupted = 'corrupted';
  static const String transfer = 'transfer';
  static const String unsupported = 'unsupported';

  /// Every error name a download list row or pump reply may carry.
  static const Set<String> values = <String>{
    cancelled,
    revoked,
    identityMismatch,
    corrupted,
    transfer,
    unsupported,
  };
}

/// A download attempt identity: the job and its attempt serial. Every host
/// callback is fenced on this ticket (D34); resume and retry mint a fresh
/// serial, so callbacks tagged with a retired serial are refused or ignored.
class DownloadAttemptRef {
  DownloadAttemptRef(this.job, this.serial) {
    _validateU64(job, 'job');
    _validateU64(serial, 'serial');
  }

  /// Canonical unsigned 64-bit decimal job identity.
  final String job;

  /// Canonical unsigned 64-bit decimal attempt serial.
  final String serial;

  @override
  bool operator ==(Object other) =>
      other is DownloadAttemptRef && job == other.job && serial == other.serial;

  @override
  int get hashCode => Object.hash(job, serial);

  @override
  String toString() => '$job:$serial';
}

/// Outcome of a `download.start` or `download.retry` request.
class DownloadStartResult {
  DownloadStartResult({
    required this.job,
    required this.sourceId,
    required this.attempt,
    required this.phase,
  }) {
    _validateU64(job, 'job');
    _validateU64(sourceId, 'sourceId');
    if (!DownloadPhase.values.contains(phase)) {
      throw ArgumentError.value(phase, 'phase', 'unsupported download phase');
    }
  }

  /// Canonical unsigned 64-bit decimal job identity.
  final String job;

  /// Canonical unsigned 64-bit decimal source identity of the published copy.
  final String sourceId;

  /// The current attempt identity; tag every host callback with it.
  final DownloadAttemptRef attempt;

  /// The job phase after the request (`active` on a fresh start).
  final String phase;

  @override
  String toString() =>
      'DownloadStartResult($job, source:$sourceId, attempt:$attempt, $phase)';
}

/// One download job row returned by `download.list`.
class DownloadJobRow {
  DownloadJobRow({
    required this.job,
    required this.sourceId,
    required this.item,
    required this.phase,
    required this.bytes,
    this.attempt,
    this.error,
  }) {
    _validateU64(job, 'job');
    _validateU64(sourceId, 'sourceId');
    _validateU64(bytes, 'bytes');
    if (!DownloadPhase.values.contains(phase)) {
      throw ArgumentError.value(phase, 'phase', 'unsupported download phase');
    }
    if (error != null && !DownloadErrors.values.contains(error)) {
      throw ArgumentError.value(error, 'error', 'unsupported download error');
    }
  }

  /// Canonical unsigned 64-bit decimal job identity.
  final String job;

  /// Canonical unsigned 64-bit decimal source identity.
  final String sourceId;

  /// The downloaded track (provider downloads are track-only).
  final ItemRef item;

  /// The job phase.
  final String phase;

  /// Bytes transferred so far, as a canonical unsigned 64-bit decimal string.
  final String bytes;

  /// The current attempt identity; null when the row carries none.
  final DownloadAttemptRef? attempt;

  /// The failure name for a failed or revoked job; null otherwise.
  final String? error;

  @override
  bool operator ==(Object other) =>
      other is DownloadJobRow &&
      job == other.job &&
      sourceId == other.sourceId &&
      item.kind == other.item.kind &&
      item.id == other.item.id &&
      phase == other.phase &&
      bytes == other.bytes &&
      attempt == other.attempt &&
      error == other.error;

  @override
  int get hashCode => Object.hash(
    job,
    sourceId,
    item.kind,
    item.id,
    phase,
    bytes,
    attempt,
    error,
  );

  @override
  String toString() =>
      'DownloadJobRow($job, source:$sourceId, $item, $phase, bytes:$bytes'
      '${attempt == null ? '' : ', attempt:$attempt'}'
      '${error == null ? '' : ', error:$error'})';
}

/// Outcome of a `download.list` request.
class DownloadListResult {
  DownloadListResult({
    required this.revision,
    required this.total,
    required this.hasMore,
    required List<DownloadJobRow> rows,
  }) : rows = List<DownloadJobRow>.unmodifiable(rows) {
    _validateU64(revision, 'revision');
    _validateU64(total, 'total');
  }

  /// Stable download revision for continuation fencing.
  final String revision;

  /// Total registered job count as a canonical unsigned 64-bit string.
  final String total;

  /// Whether additional jobs follow this bounded page.
  final bool hasMore;

  /// Bounded page rows in registration order.
  final List<DownloadJobRow> rows;
}

/// Outcome of a `download.pause`, `download.resume`, `download.cancel` or
/// `download.remove` request.
class DownloadJobState {
  const DownloadJobState({
    required this.changed,
    this.job,
    this.phase,
    this.attempt,
  });

  /// Whether the host returned a value; false only for a bare noop reply
  /// (an unknown or retired job on cancel/remove).
  final bool changed;

  /// Canonical unsigned 64-bit decimal job identity; null on a noop.
  final String? job;

  /// The job phase after the request; null on a noop.
  final String? phase;

  /// The current attempt after the transition. Present on pause/resume
  /// replies (resume mints a fresh serial); absent on cancel/remove replies
  /// and on noops.
  final DownloadAttemptRef? attempt;

  @override
  String toString() =>
      'DownloadJobState(changed:$changed, job:$job, phase:$phase, attempt:$attempt)';
}

/// Outcome of a `download.event` host-pump request.
class DownloadEventResult {
  const DownloadEventResult({
    required this.changed,
    this.job,
    this.phase,
    this.bytes,
    this.error,
  });

  /// Whether the host applied the pump event and returned a value; false for
  /// a silent noop (stale or foreign attempt, duplicate, regressing or
  /// out-of-phase event).
  final bool changed;

  /// Canonical unsigned 64-bit decimal job identity; null on a noop.
  final String? job;

  /// The job phase after the event; null on a noop.
  final String? phase;

  /// Bytes transferred so far as a canonical unsigned 64-bit decimal string;
  /// null on a noop.
  final String? bytes;

  /// The failure name when the event failed the job; null otherwise.
  final String? error;

  @override
  String toString() =>
      'DownloadEventResult(changed:$changed, job:$job, phase:$phase, '
      'bytes:$bytes, error:$error)';
}

/// Outcome of a `download.restore` request; the phase is always `published`.
class DownloadRestoreResult {
  DownloadRestoreResult({
    required this.job,
    required this.sourceId,
    required this.phase,
  }) {
    _validateU64(job, 'job');
    _validateU64(sourceId, 'sourceId');
    if (phase != DownloadPhase.published) {
      throw ArgumentError.value(
        phase,
        'phase',
        'a download restore always answers published',
      );
    }
  }

  /// Canonical unsigned 64-bit decimal job identity.
  final String job;

  /// Canonical unsigned 64-bit decimal source identity of the restored copy.
  final String sourceId;

  /// Always `published`.
  final String phase;

  @override
  String toString() =>
      'DownloadRestoreResult($job, source:$sourceId, $phase)';
}

/// A local file verification ticket minted by `local_file.begin` and
/// consumed by `local_file.verified` (app/wire_local_files.blood). The
/// ticket is single-use and bound to the fresh session scope and file
/// identity (D34/D49); a retired, replayed or foreign ticket refuses
/// `stale_verification`.
class LocalFileVerification {
  LocalFileVerification(this.session, this.serial) {
    _validateU64(session, 'session');
    _validateU64(serial, 'serial');
  }

  /// Canonical unsigned 64-bit decimal session scope of the ticket.
  final String session;

  /// Canonical unsigned 64-bit decimal ticket serial.
  final String serial;

  @override
  bool operator ==(Object other) =>
      other is LocalFileVerification &&
      session == other.session &&
      serial == other.serial;

  @override
  int get hashCode => Object.hash(session, serial);

  @override
  String toString() => '$session:$serial';
}

/// Outcome of a `local_file.begin` request.
class LocalFileBeginResult {
  LocalFileBeginResult({required this.fileId, required this.verification}) {
    _validateU64(fileId, 'fileId');
  }

  /// Canonical unsigned 64-bit decimal host-minted file identity.
  final String fileId;

  /// The fresh single-use verification ticket; pass it to
  /// [BridgeClient.verifyLocalFile].
  final LocalFileVerification verification;

  @override
  String toString() =>
      'LocalFileBeginResult($fileId, verification:$verification)';
}

/// Outcome of a `local_file.verified` or `local_file.restore` request.
class LocalFileLinkResult {
  LocalFileLinkResult({required this.fileId, required this.linked}) {
    _validateU64(fileId, 'fileId');
  }

  /// Canonical unsigned 64-bit decimal host-minted file identity.
  final String fileId;

  /// Whether the file source is linked to its item; always true on an
  /// applied reply.
  final bool linked;

  @override
  bool operator ==(Object other) =>
      other is LocalFileLinkResult &&
      fileId == other.fileId &&
      linked == other.linked;

  @override
  int get hashCode => Object.hash(fileId, linked);

  @override
  String toString() => 'LocalFileLinkResult($fileId, linked:$linked)';
}

/// One linked local file row returned by `local_file.list`.
class LocalFileRow {
  LocalFileRow({required this.fileId, required this.item}) {
    _validateU64(fileId, 'fileId');
  }

  /// Canonical unsigned 64-bit decimal host-minted file identity.
  final String fileId;

  /// The linked track (local files are track-only).
  final ItemRef item;

  @override
  bool operator ==(Object other) =>
      other is LocalFileRow &&
      fileId == other.fileId &&
      item.kind == other.item.kind &&
      item.id == other.item.id;

  @override
  int get hashCode => Object.hash(fileId, item.kind, item.id);

  @override
  String toString() => 'LocalFileRow($fileId, $item)';
}

/// Outcome of a `local_file.list` request.
class LocalFileListResult {
  LocalFileListResult({
    required this.revision,
    required this.total,
    required this.hasMore,
    required List<LocalFileRow> rows,
  }) : rows = List<LocalFileRow>.unmodifiable(rows) {
    _validateU64(revision, 'revision');
    _validateU64(total, 'total');
  }

  /// Stable local file revision for continuation fencing.
  final String revision;

  /// Total linked file count as a canonical unsigned 64-bit string.
  final String total;

  /// Whether additional rows follow this bounded page.
  final bool hasMore;

  /// Bounded page rows in ascending file ID order.
  final List<LocalFileRow> rows;
}

/// One host event decoded from a response line.
class BridgeEvent {
  BridgeEvent({required this.seq, required this.change});

  /// Canonical decimal sequence value, strictly increasing per session.
  final String seq;

  /// The decoded change object, e.g. a favorite or position change.
  final Map<String, Object?> change;
}

/// Validates a correlated reply and the events that arrived with it, before
/// any event is emitted or client state mutates. Throws to fail the request
/// and suppress those events.
typedef _ReplyCheck = void Function(
  Map<String, Object?> reply,
  List<Map<String, Object?>> events,
);

class _Pending {
  _Pending(this.id);

  final BigInt id;
  final Completer<Map<String, Object?>> completer =
      Completer<Map<String, Object?>>();
}

/// Reusable pure Dart client for the v1 wire protocol ([wire.dart]).
///
/// Correlation is strict: every response line must carry the request session,
/// exactly one reply must carry the request id, and event sequence values
/// must strictly increase within one connection. Request ids increase
/// monotonically for the whole client lifetime, including across reconnects;
/// clients multiplexed onto one host session share a [BridgeIdCounter] so
/// their ids never collide on the host.
/// Every wait is bounded by [timeout]. [reconnect] and [detach] retire all
/// pending requests with [BridgeRetiredException]; late responses for retired
/// or timed-out requests are dropped. Events are emitted only after the reply
/// they arrived with has been validated, so a malformed or mismatched result
/// suppresses its events. Only the most recently initiated [attach] applies:
/// a newer [attach], [reconnect] or [detach] retires an in-flight attach with
/// [BridgeRetiredException] before it can mutate the stored generation.
class BridgeClient {
  BridgeClient(
    this._exchange, {
    Duration timeout = _defaultTimeout,
    void Function(BridgeEvent event)? onEvent,
    BridgeIdCounter? ids,
  }) : _timeout = timeout,
       _onEvent = onEvent,
       _ids = ids {
    if (timeout <= Duration.zero) {
      throw ArgumentError.value(timeout, 'timeout', 'must be positive');
    }
  }

  final BridgeExchange _exchange;
  final Duration _timeout;

  /// Shared request-id source; null keeps the private per-client counter.
  final BridgeIdCounter? _ids;

  /// Receives every validated event. Must not throw; a throwing handler
  /// fails the in-flight request with that error.
  final void Function(BridgeEvent event)? _onEvent;

  final Map<BigInt, _Pending> _pending = <BigInt, _Pending>{};
  BigInt _nextId = BigInt.one;
  int _epoch = 0;
  int _attachToken = 0;
  String? _session;
  String? _generation;
  BigInt? _lastEventSeq;

  /// Whether a [projectLyrics] call is currently streaming chunks; a second
  /// call while one is in flight is rejected with [StateError].
  bool _lyricsProjectInFlight = false;

  /// Broadcasts every validated event belonging to the current attachment
  /// generation. Events tagged with a retired generation are silently dropped
  /// and never emitted. Closed by [close].
  final StreamController<BridgeEvent> _eventController =
      StreamController<BridgeEvent>.broadcast();

  /// The current session, null while detached.
  String? get session => _session;

  /// The attached client generation, null while detached or not attached.
  String? get generation => _generation;

  bool get isConnected => _session != null;

  /// A broadcast stream of every validated [BridgeEvent] for the current
  /// attachment generation, in strictly increasing `seq` order. Both events
  /// returned from commands and host-pushed events injected via
  /// [deliverPushEvent] appear here. Events from retired generations are
  /// silently dropped. Multiple subscribers each observe the same stream.
  Stream<BridgeEvent> get events => _eventController.stream;

  /// Injects a host-pushed event tagged with [generation]. When [generation]
  /// does not match the current attached generation — because it is retired,
  /// because the client is detached, or because a newer [attach] bumped the
  /// generation — the event is silently dropped and never emitted on
  /// [events]. No-op after [close].
  void deliverPushEvent(String generation, BridgeEvent event) {
    if (generation != _generation) return;
    if (_eventController.isClosed) return;
    _eventController.add(event);
  }

  /// Closes the [events] stream. No further events are emitted on it;
  /// existing subscribers receive a done event. The client remains usable for
  /// commands; [deliverPushEvent] becomes a no-op.
  Future<void> close() => _eventController.close();

  /// Establishes [session] with a `hello`. The host supplies a fresh session
  /// id out of band. Fails while already connected; a failed hello leaves
  /// the client detached.
  Future<void> connect(String session) async {
    if (_session != null) {
      throw StateError('already connected; call reconnect or detach first');
    }
    await _establish(session);
  }

  /// Retires every pending request, then establishes [session] with a fresh
  /// `hello`. Request ids keep increasing across the reconnect. Call
  /// [attach] again before sending client-scoped commands.
  Future<void> reconnect(String session) => _establish(session);

  /// Retires every pending request and detaches. Idempotent.
  void detach() {
    _epoch += 1;
    _retireAll('detached');
    _session = null;
    _generation = null;
    _lastEventSeq = null;
  }

  /// Attaches to the current session and returns the snapshot. The attached
  /// generation is stored and sent with later client-scoped commands.
  /// Re-attaching replaces the previous client and its generation.
  ///
  /// Every attachment field is validated before the generation mutates,
  /// including that `active.load.session` equals the connection session, so a
  /// malformed reply leaves the client unattached. Only the most recently
  /// initiated attach applies: a concurrent attach started later, or a
  /// [detach] or [reconnect] while the reply is in flight or being applied,
  /// retires this attach with [BridgeRetiredException] and leaves the stored
  /// generation untouched.
  Future<AttachSnapshot> attach() async {
    final session = _requireSession();
    final epoch = _epoch;
    final token = ++_attachToken;
    AttachSnapshot? snapshot;
    await _send(
      'attach',
      <String, Object?>{},
      withClient: false,
      check: (reply, _) {
        if (epoch != _epoch || session != _session || token != _attachToken) {
          throw BridgeRetiredException(
            'attach retired while the reply was in flight',
          );
        }
        snapshot = _parseAttachSnapshot(reply, session);
      },
    );
    // The reply arrived and validated; re-check the lifecycle before mutating
    // the generation so a detach, reconnect or newer attach during completion
    // still wins.
    if (epoch != _epoch || session != _session) {
      throw BridgeRetiredException(
        'attach retired: the session changed while completing',
      );
    }
    if (token != _attachToken) {
      throw BridgeRetiredException(
        'attach retired: superseded by a newer attach',
      );
    }
    final completed = snapshot!;
    _generation = completed.generation;
    return completed;
  }

  /// Sets the favorite flag of [item]. Requires a prior [attach]; a
  /// `stale_client` refusal raises [BridgeRefusedException] and callers
  /// should re-attach. Returns whether the flag changed.
  ///
  /// The reply change and every favorite event arriving with the reply must
  /// carry [item]; a mismatch raises [BridgeProtocolException] and no event is
  /// emitted, because events are emitted only after the command result they
  /// arrive with has been validated.
  Future<FavoriteResult> setFavorite(ItemRef item, bool value) async {
    _requireSession();
    if (_generation == null) {
      throw StateError('attach before sending client-scoped commands');
    }
    FavoriteResult? result;
    await _send(
      'favorite.set',
      <String, Object?>{
        'item': <String, Object?>{'kind': item.kind, 'id': item.id},
        'value': value,
      },
      withClient: true,
      check: (reply, events) {
        result = _checkedFavoriteResult(reply, events, item);
      },
    );
    return result!;
  }

  /// Sets the saved flag of [item] through `save.set`. Requires a prior
  /// [attach]; a `stale_client` refusal raises [BridgeRefusedException].
  ///
  /// The reply change and every save event arriving with the reply must carry
  /// [item]; a mismatch raises [BridgeProtocolException] and no event is
  /// emitted.
  Future<SaveResult> setSaved(ItemRef item, bool value) async {
    _requireSession();
    if (_generation == null) {
      throw StateError('attach before sending client-scoped commands');
    }
    SaveResult? result;
    await _send(
      'save.set',
      <String, Object?>{
        'item': <String, Object?>{'kind': item.kind, 'id': item.id},
        'value': value,
      },
      withClient: true,
      check: (reply, events) {
        result = _checkedSaveResult(reply, events, item, value);
      },
    );
    return result!;
  }

  /// Starts playback of the queue occurrence [load] through `playback.play`.
  /// The load identity selects the exact queue entry; the host allocates a
  /// fresh active load and reports it in the result. Requires a prior
  /// [attach].
  Future<PlaybackResult> play(LoadRef load) => _playbackOp('playback.play', {
    'entry': <String, Object?>{'session': load.session, 'serial': load.serial},
  });

  /// Pauses the active load [load] through `playback.pause`. Requires a prior
  /// [attach]; a load that is not the active one is refused `stale_load`.
  Future<PlaybackResult> pause(LoadRef load) => _playbackOp('playback.pause', {
    'load': <String, Object?>{'session': load.session, 'serial': load.serial},
  });

  /// Advances to the next queue entry through `playback.next`. A boundary
  /// no-op (repeat off, single entry) returns `changed: false`. Requires a
  /// prior [attach].
  Future<PlaybackResult> next(LoadRef load) => _playbackOp('playback.next', {
    'load': <String, Object?>{'session': load.session, 'serial': load.serial},
  });

  /// Walks back to the previous queue entry through `playback.previous`. A
  /// boundary no-op returns `changed: false`. Requires a prior [attach].
  Future<PlaybackResult> previous(LoadRef load) =>
      _playbackOp('playback.previous', {
        'load': <String, Object?>{
          'session': load.session,
          'serial': load.serial,
        },
      });

  /// Reports that the active load [load] reached its natural end through
  /// `playback.ended`. The host advances, repeats or stops playback and
  /// reports the transition; an ignored end returns `changed: false`.
  /// Requires a prior [attach]; a load that is not the active one is refused
  /// `stale_load`.
  Future<PlaybackResult> ended(LoadRef load) => _playbackOp('playback.ended', {
    'load': <String, Object?>{'session': load.session, 'serial': load.serial},
  });

  Future<PlaybackResult> _playbackOp(
    String op,
    Map<String, Object?> args,
  ) async {
    final session = _requireSession();
    if (_generation == null) {
      throw StateError('attach before sending client-scoped commands');
    }
    PlaybackResult? result;
    await _send(
      op,
      args,
      withClient: true,
      check: (reply, events) {
        result = _checkedPlaybackResult(reply, events, session);
      },
    );
    return result!;
  }

  /// Requests a seek on [load] to [targetMs]. Requires a prior [attach].
  ///
  /// The reply must carry `change: null` and a matching seek token value. Any
  /// position event arriving with the reply must match [load] and, when
  /// carrying `seek_serial`, match the returned seek serial; otherwise the
  /// request fails with [BridgeProtocolException] and its events are suppressed.
  Future<SeekResult> seek(LoadRef load, String targetMs) async {
    _validateU64(targetMs, 'targetMs');
    _requireSession();
    if (_generation == null) {
      throw StateError('attach before sending client-scoped commands');
    }
    SeekResult? result;
    await _send(
      'seek',
      <String, Object?>{
        'load': <String, Object?>{
          'session': load.session,
          'serial': load.serial,
        },
        'target_ms': targetMs,
      },
      withClient: true,
      check: (reply, events) {
        result = _checkedSeekResult(reply, events, load, targetMs);
      },
    );
    return result!;
  }

  /// Reports a backend position sample [ms] for [load], optionally tagged with
  /// [seekSerial]. Requires a prior [attach].
  ///
  /// The reply change (when non-null) and every position event arriving with
  /// the reply must carry [load]; a mismatch raises [BridgeProtocolException]
  /// before any event is emitted.
  Future<PositionResult> reportPosition(
    LoadRef load,
    String ms, {
    String? seekSerial,
  }) async {
    _validateU64(ms, 'ms');
    if (seekSerial != null) _validateU64(seekSerial, 'seekSerial');
    _requireSession();
    if (_generation == null) {
      throw StateError('attach before sending client-scoped commands');
    }
    PositionResult? result;
    await _send(
      'position',
      <String, Object?>{
        'load': <String, Object?>{
          'session': load.session,
          'serial': load.serial,
        },
        'ms': ms,
        if (seekSerial != null) 'seek_serial': seekSerial,
      },
      withClient: true,
      check: (reply, events) {
        result = _checkedPositionResult(reply, events, load);
      },
    );
    return result!;
  }

  /// Most recent retained items, newest first. Durable handles only.
  Future<List<ItemRef>> recentHistory({int limit = 200}) async {
    if (limit < 0 || limit > 200) throw RangeError.range(limit, 0, 200);
    if (_generation == null) throw StateError('attach before reading history');
    late List<ItemRef> result;
    await _send(
      'history.recent',
      {'limit': '$limit'},
      withClient: true,
      check: (reply, _) {
        final applied = _expectApplied(reply);
        final value = applied['value'];
        if (applied['change'] != null ||
            value is! Map ||
            value['items'] is! List ||
            value['total'] is! String) {
          throw BridgeProtocolException('Malformed history.recent reply');
        }
        final rows = value['items'] as List;
        final total = BigInt.parse(value['total'] as String);
        if (rows.length != (total > BigInt.from(limit) ? limit : total.toInt())) {
          throw BridgeProtocolException('Inconsistent history.recent count');
        }
        result = List.unmodifiable([
          for (final (i, row) in rows.indexed)
            _parseItem(row, 'history.recent.items[$i]'),
        ]);
      },
    );
    return result;
  }

  /// Maximum UTF-8 bytes accepted for one lyrics projection, matching the
  /// Blood `MAX_PLAIN_BYTES` cap of 256 KiB.
  static const int _maxLyricsBytes = 262144;

  /// API v1 commands are limited to 4096 UTF-8 bytes on the wire.
  static const int _maxCommandBytes = 4096;

  /// Streams [text] to the host as a `lyrics.project` projection on [load],
  /// chunked so every command fits the 4096-byte API v1 limit even under a
  /// maximal envelope. [synced] selects the `synced` format (timed lyrics)
  /// instead of `plain`. Returns true when the host accepted the final chunk
  /// with the requested format; false when the final chunk settled as
  /// `unavailable`.
  ///
  /// The text is capped at 256 KiB of UTF-8 and must be well-formed UTF-16
  /// (no unpaired surrogates), so every chunk boundary lands on a Unicode
  /// code point boundary and every `start` offset is an exact UTF-8 byte
  /// offset. Chunks carry the cumulative byte offset in `start` and only the
  /// last carries `final: true`. Every reply must arrive with `change: null`
  /// and no events, report the expected cumulative `received_bytes`, answer
  /// `pending` on non-final chunks, and answer the requested format or
  /// `unavailable` on the final chunk; anything else raises
  /// [BridgeProtocolException]. A second call while one is in flight raises
  /// [StateError]; transport, refusal and failure errors propagate.
  /// Requires a prior [attach].
  Future<bool> projectLyrics(
    LoadRef load,
    String text, {
    required bool synced,
  }) async {
    _validateWellFormed(text);
    if (utf8.encode(text).length > _maxLyricsBytes) {
      throw ArgumentError.value(
        text.length,
        'text',
        'exceeds the $_maxLyricsBytes-byte UTF-8 lyrics cap',
      );
    }
    if (_lyricsProjectInFlight) {
      throw StateError('a lyrics projection is already in flight');
    }
    _lyricsProjectInFlight = true;
    try {
      _requireSession();
      if (_generation == null) {
        throw StateError('attach before sending client-scoped commands');
      }
      final format = synced ? 'synced' : 'plain';
      final chunks = _chunkLyricsProject(text);
      var start = 0;
      var accepted = false;
      for (var index = 0; index < chunks.length; index++) {
        final chunk = chunks[index];
        final isFinal = index == chunks.length - 1;
        final expected = start + utf8.encode(chunk).length;
        await _send(
          'lyrics.project',
          <String, Object?>{
            'load': <String, Object?>{
              'session': load.session,
              'serial': load.serial,
            },
            'text': chunk,
            'format': format,
            'start': '$start',
            'final': isFinal,
          },
          withClient: true,
          check: (reply, events) {
            if (events.isNotEmpty) {
              throw BridgeProtocolException(
                'lyrics.project returned ${events.length} unexpected events',
              );
            }
            final applied = _expectApplied(reply);
            if (applied['change'] != null) {
              throw BridgeProtocolException(
                'lyrics.project returned unexpected change ${applied['change']}',
              );
            }
            final value = applied['value'];
            if (value is! Map) {
              throw BridgeProtocolException(
                'lyrics.project reply carries no value',
              );
            }
            final map = value.cast<String, Object?>();
            final status = map['lyrics_status'];
            final received = map['received_bytes'];
            if (status is! String || received is! String) {
              throw BridgeProtocolException(
                'lyrics.project value has bad fields',
              );
            }
            if (received != '$expected') {
              throw BridgeProtocolException(
                'lyrics.project received_bytes $received does not match '
                'the expected cumulative $expected',
              );
            }
            if (isFinal) {
              if (status != format && status != 'unavailable') {
                throw BridgeProtocolException(
                  'lyrics.project final status $status is neither $format '
                  'nor unavailable',
                );
              }
              accepted = status == format;
            } else if (status != 'pending') {
              throw BridgeProtocolException(
                'lyrics.project non-final status $status is not pending',
              );
            }
          },
        );
        start = expected;
      }
      return accepted;
    } finally {
      _lyricsProjectInFlight = false;
    }
  }

  /// Throws [ArgumentError] when [text] holds an unpaired surrogate, which
  /// has no faithful UTF-8 byte offset on the wire.
  static void _validateWellFormed(String text) {
    for (var index = 0; index < text.length; index++) {
      final unit = text.codeUnitAt(index);
      if (unit >= 0xd800 && unit <= 0xdbff) {
        if (index + 1 >= text.length) {
          throw ArgumentError.value(
            text,
            'text',
            'contains an unpaired surrogate at $index',
          );
        }
        final low = text.codeUnitAt(index + 1);
        if (low < 0xdc00 || low > 0xdfff) {
          throw ArgumentError.value(
            text,
            'text',
            'contains an unpaired surrogate at $index',
          );
        }
        index++;
      } else if (unit >= 0xdc00 && unit <= 0xdfff) {
        throw ArgumentError.value(
          text,
          'text',
          'contains an unpaired surrogate at $index',
        );
      }
    }
  }

  /// Splits [text] into `lyrics.project` chunks whose JSON-escaped content
  /// keeps each whole command within 4096 UTF-8 bytes under a maximal
  /// envelope: every decimal field (request id, session, generation, load
  /// and start) at its 20-digit u64 width, the longer `synced` format word
  /// and `final: false`. Chunks split only at Unicode code point boundaries,
  /// so no surrogate pair is ever divided. Empty text yields one empty
  /// final chunk.
  List<String> _chunkLyricsProject(String text) {
    const wide = '18446744073709551615';
    final template = <String, Object?>{
      'v': 1,
      'kind': 'command',
      'id': wide,
      'session': wide,
      'client': <String, Object?>{'session': wide, 'generation': wide},
      'op': 'lyrics.project',
      'args': <String, Object?>{
        'load': <String, Object?>{'session': wide, 'serial': wide},
        'text': '',
        'format': 'synced',
        'start': wide,
        'final': false,
      },
    };
    // The template carries an empty text; a real command replaces those two
    // quote bytes with the escaped chunk between them, so the escaped
    // content budget is what remains of the 4096-byte command limit. Every
    // real envelope field is no wider than its template counterpart.
    final budget = _maxCommandBytes - utf8.encode(jsonEncode(template)).length;
    if (budget < 6) {
      throw StateError('lyrics.project envelope leaves no room for text');
    }
    // Code-unit offsets of every Unicode code point boundary.
    final boundaries = <int>[0];
    var index = 0;
    while (index < text.length) {
      final unit = text.codeUnitAt(index);
      if (unit >= 0xd800 && unit <= 0xdbff && index + 1 < text.length) {
        final low = text.codeUnitAt(index + 1);
        if (low >= 0xdc00 && low <= 0xdfff) {
          index += 2;
          boundaries.add(index);
          continue;
        }
      }
      index += 1;
      boundaries.add(index);
    }
    int escapedSize(int from, int to) =>
        utf8.encode(jsonEncode(text.substring(from, to))).length - 2;
    final chunks = <String>[];
    var start = 0;
    while (start < boundaries.length - 1) {
      // Largest code-point prefix whose escaped size fits the budget;
      // escaped size never shrinks as the prefix grows, so binary search
      // applies. One code point escapes to at most 6 bytes, within budget.
      var low = start + 1;
      var high = boundaries.length - 1;
      while (low < high) {
        final mid = (low + high + 1) ~/ 2;
        if (escapedSize(boundaries[start], boundaries[mid]) <= budget) {
          low = mid;
        } else {
          high = mid - 1;
        }
      }
      chunks.add(text.substring(boundaries[start], boundaries[low]));
      start = low;
    }
    if (chunks.isEmpty) chunks.add('');
    return chunks;
  }

  /// Reads all queue occurrences, the selected entry, and active playback
  /// through API v1 `queue.list`. Read-only; requires a prior [attach].
  /// When [includeMode] is enabled the request carries `includeMode: true`
  /// and the reply may expose the effective shuffle and repeat modes on
  /// [QueueListResult.shuffle] and [QueueListResult.repeat]; otherwise the
  /// request args stay empty and both fields are null.
  Future<QueueListResult> queueList({bool includeMode = false}) async {
    final session = _requireSession();
    if (_generation == null) {
      throw StateError('attach before sending client-scoped commands');
    }
    QueueListResult? result;
    await _send(
      'queue.list',
      <String, Object?>{
        if (includeMode) 'includeMode': true,
      },
      withClient: true,
      check: (reply, _) {
        result = _checkedQueueListResult(reply, session);
      },
    );
    return result!;
  }

  /// Page size requested from the host for paged list aggregation, matching
  /// the Blood `MAX_BROWSE_PAGE` cap of 128 rows per page.
  static const String _pagedLimit = '128';

  /// Maximum pages aggregated by one paged list call. Bounds the walk even
  /// when a hostile host keeps answering `has_more: true` forever.
  static const int _maxPagedPages = 65536;

  static void _checkPage(String op, bool hasMore, Iterable<Object> ids) {
    final count = ids.length;
    if (count > int.parse(_pagedLimit) || (hasMore && count == 0)) {
      throw BridgeProtocolException('$op returned an invalid page size $count');
    }
    if (ids.toSet().length != count) {
      throw BridgeProtocolException('$op repeated an identity within a page');
    }
  }

  /// Reads every queue occurrence through API v1 `queue.page`, aggregating
  /// bounded pages into one [QueueListResult]. Requires a prior [attach].
  ///
  /// The first page is requested without a revision; continuation pages carry
  /// the first page's `revision` so a concurrent queue mutation refuses the
  /// walk with `stale_revision` ([BridgeRefusedException]) instead of
  /// returning a torn read. Duplicate occurrence identities across pages,
  /// a revision or total change mid-walk, a row count that disagrees with
  /// the announced `total`, or more than [_maxPagedPages] pages raise
  /// [BridgeProtocolException]. When [includeMode] is enabled every page
  /// request carries `includeMode: true` and the first page's modes are
  /// reported on the result.
  ///
  /// The only fallback is a host that answers the first page with a
  /// protocol-level `unknown_op` error (it predates `queue.page`): the client
  /// then delegates to [queueList]. Any other failure propagates.
  Future<QueueListResult> queueListPaged({bool includeMode = false}) async {
    final session = _requireSession();
    if (_generation == null) {
      throw StateError('attach before sending client-scoped commands');
    }
    final QueuePageResult first;
    try {
      first = await _queuePage(
        session,
        start: '0',
        includeMode: includeMode,
      );
    } on BridgeErrorException catch (error) {
      if (error.code != 'unknown_op') rethrow;
      return queueList(includeMode: includeMode);
    }
    final total = BigInt.parse(first.total).toInt();
    final entries = <QueueRow>[...first.rows];
    final seen = <LoadRef>{...first.rows.map((row) => row.entry)};
    var shuffle = first.shuffle;
    var repeat = first.repeat;
    var selected = first.selected;
    var active = first.active;
    var hasMore = first.hasMore;
    var pages = 1;
    while (hasMore) {
      if (pages >= _maxPagedPages) {
        throw BridgeProtocolException(
          'queue.page exceeded $_maxPagedPages pages without completing',
        );
      }
      if (entries.length >= total) {
        throw BridgeProtocolException(
          'queue.page has_more past announced total ${first.total}',
        );
      }
      final next = await _queuePage(
        session,
        start: entries.length.toString(),
        revision: first.revision,
        includeMode: includeMode,
      );
      pages += 1;
      if (next.revision != first.revision) {
        throw BridgeProtocolException(
          'queue.page revision ${first.revision} changed to '
          '${next.revision} mid-walk',
        );
      }
      if (next.total != first.total) {
        throw BridgeProtocolException(
          'queue.page total ${first.total} changed to ${next.total} mid-walk',
        );
      }
      for (final row in next.rows) {
        if (!seen.add(row.entry)) {
          throw BridgeProtocolException(
            'queue.page returned duplicate occurrence ${row.entry} across pages',
          );
        }
        entries.add(row);
      }
      shuffle = next.shuffle ?? shuffle;
      repeat = next.repeat ?? repeat;
      selected = next.selected;
      active = next.active;
      hasMore = next.hasMore;
    }
    if (entries.length != total) {
      throw BridgeProtocolException(
        'queue.page walked ${entries.length} rows but announced total '
        '${first.total}',
      );
    }
    return QueueListResult(
      entries: entries,
      selected: selected,
      active: active,
      shuffle: shuffle,
      repeat: repeat,
    );
  }

  /// Sends one `queue.page` request and validates the reply.
  Future<QueuePageResult> _queuePage(
    String session, {
    required String start,
    String? revision,
    bool includeMode = false,
  }) async {
    _validateU64(start, 'start');
    if (revision != null) _validateU64(revision, 'revision');
    QueuePageResult? result;
    await _send(
      'queue.page',
      <String, Object?>{
        'start': start,
        'limit': _pagedLimit,
        if (revision != null) 'revision': revision,
        if (includeMode) 'includeMode': true,
      },
      withClient: true,
      check: (reply, _) {
        result = _checkedQueuePageResult(reply, session);
      },
    );
    return result!;
  }

  /// Appends [trackId] to the queue through API v1 `queue.enqueue`.
  /// Requires a prior [attach].
  ///
  /// The reply change and every `enqueued` event arriving with it must match
  /// [trackId], the connection session, and the minted occurrence identity.
  Future<QueueEnqueueResult> enqueueTrack(String trackId) async {
    _validateU64(trackId, 'trackId');
    final session = _requireSession();
    if (_generation == null) {
      throw StateError('attach before sending client-scoped commands');
    }
    QueueEnqueueResult? result;
    await _send(
      'queue.enqueue',
      <String, Object?>{'track_id': trackId},
      withClient: true,
      check: (reply, events) {
        result = _checkedQueueEnqueueResult(reply, events, session, trackId);
      },
    );
    return result!;
  }

  /// Appends every track in [trackIds] to the queue through API v1
  /// `queue.enqueue_many`. The batch is atomic: the host appends all tracks
  /// or none. Requires a prior [attach].
  ///
  /// [trackIds] must hold 1 to 64 canonical unsigned 64-bit decimal strings.
  /// The reply change and every `enqueued` event arriving with it carry the
  /// first appended occurrence, so — exactly like `queue.enqueue` — they are
  /// validated against the first track id only.
  Future<QueueEnqueueResult> enqueueMany(List<String> trackIds) async {
    if (trackIds.isEmpty || trackIds.length > 64) {
      throw ArgumentError.value(
        trackIds.length,
        'trackIds',
        'must contain 1 to 64 track ids',
      );
    }
    for (var i = 0; i < trackIds.length; i++) {
      _validateU64(trackIds[i], 'trackIds[$i]');
    }
    final first = trackIds.first;
    final session = _requireSession();
    if (_generation == null) {
      throw StateError('attach before sending client-scoped commands');
    }
    QueueEnqueueResult? result;
    await _send(
      'queue.enqueue_many',
      <String, Object?>{'track_ids': trackIds},
      withClient: true,
      check: (reply, events) {
        result = _checkedQueueEnqueueResult(
          reply,
          events,
          session,
          first,
          op: 'queue.enqueue_many',
        );
      },
    );
    return result!;
  }

  /// Removes the queue occurrence [entry] through API v1 `queue.remove`.
  /// Requires a prior [attach]; a missing occurrence is refused `stale_load`.
  ///
  /// The reply change (when non-null) and every `removed` event arriving with
  /// it must carry [entry] on the connection session.
  Future<QueueRemoveResult> removeQueueEntry(LoadRef entry) async {
    final session = _requireSession();
    if (_generation == null) {
      throw StateError('attach before sending client-scoped commands');
    }
    QueueRemoveResult? result;
    await _send(
      'queue.remove',
      <String, Object?>{
        'entry': <String, Object?>{
          'session': entry.session,
          'serial': entry.serial,
        },
      },
      withClient: true,
      check: (reply, events) {
        result = _checkedQueueRemoveResult(reply, events, session, entry);
      },
    );
    return result!;
  }

  /// Reads one bounded page of saved library items through API v1
  /// `library.saved_page`. Requires a prior [attach]. When [revision] is
  /// supplied and no longer matches the library generation, the host refuses
  /// with `stale_revision` ([BridgeRefusedException]).
  Future<SavedPageResult> savedPage({
    required String start,
    required String limit,
    String? revision,
  }) async {
    _validateU64(start, 'start');
    _validateU64(limit, 'limit');
    if (revision != null) _validateU64(revision, 'revision');
    _requireSession();
    if (_generation == null) {
      throw StateError('attach before sending client-scoped commands');
    }
    SavedPageResult? result;
    await _send(
      'library.saved_page',
      <String, Object?>{
        'start': start,
        'limit': limit,
        if (revision != null) 'revision': revision,
      },
      withClient: true,
      check: (reply, _) {
        result = _checkedSavedPageResult(reply, revision);
      },
    );
    return result!;
  }

  /// Reorders the queue occurrence [entry] before [before] (or to the end when
  /// [before] is null) through API v1 `queue.move`. Requires a prior [attach].
  Future<QueueMoveResult> moveQueueEntry(
    LoadRef entry, {
    LoadRef? before,
  }) async {
    final session = _requireSession();
    if (_generation == null) {
      throw StateError('attach before sending client-scoped commands');
    }
    QueueMoveResult? result;
    await _send(
      'queue.move',
      <String, Object?>{
        'entry': <String, Object?>{
          'session': entry.session,
          'serial': entry.serial,
        },
        'before': before == null
            ? null
            : <String, Object?>{
                'session': before.session,
                'serial': before.serial,
              },
      },
      withClient: true,
      check: (reply, events) {
        result = _checkedQueueMoveResult(reply, events, session, entry, before);
      },
    );
    return result!;
  }

  /// Updates queue [shuffle] and/or [repeat] (`off`, `all`, `one`) through API
  /// v1 `queue.mode`. At least one of [shuffle] or [repeat] must be supplied.
  /// Requires a prior [attach].
  Future<QueueModeResult> setQueueMode({bool? shuffle, String? repeat}) async {
    if (shuffle == null && repeat == null) {
      throw ArgumentError('setQueueMode requires shuffle or repeat');
    }
    if (repeat != null && !_repeatModes.contains(repeat)) {
      throw ArgumentError.value(repeat, 'repeat', 'unsupported repeat mode');
    }
    _requireSession();
    if (_generation == null) {
      throw StateError('attach before sending client-scoped commands');
    }
    QueueModeResult? result;
    await _send(
      'queue.mode',
      <String, Object?>{
        if (shuffle != null) 'shuffle': shuffle,
        if (repeat != null) 'repeat': repeat,
      },
      withClient: true,
      check: (reply, events) {
        result = _checkedQueueModeResult(reply, events, shuffle, repeat);
      },
    );
    return result!;
  }

  /// Lists all playlists with their id, name, revision, and track count
  /// through API v1 `playlist.list`. Read-only; requires a prior [attach].
  Future<PlaylistListResult> playlistList() async {
    _requireSession();
    if (_generation == null) {
      throw StateError('attach before sending client-scoped commands');
    }
    PlaylistListResult? result;
    await _send(
      'playlist.list',
      <String, Object?>{},
      withClient: true,
      check: (reply, _) {
        result = _checkedPlaylistListResult(reply);
      },
    );
    return result!;
  }

  /// Reads every playlist summary through API v1 `playlist.directory_page`,
  /// aggregating bounded pages into one [PlaylistListResult]. Requires a
  /// prior [attach].
  ///
  /// The first page is requested without a revision; continuation pages carry
  /// the first page's `revision` so a concurrent playlist mutation refuses
  /// the walk with `stale_revision` ([BridgeRefusedException]) instead of
  /// returning a torn read. Duplicate playlist ids across pages, a revision
  /// or total change mid-walk, a row count that disagrees with the announced
  /// `total`, or more than [_maxPagedPages] pages raise
  /// [BridgeProtocolException].
  ///
  /// The only fallback is a host that answers the first page with a
  /// protocol-level `unknown_op` error (it predates
  /// `playlist.directory_page`): the client then delegates to [playlistList].
  /// Any other failure propagates.
  Future<PlaylistListResult> playlistListPaged() async {
    final session = _requireSession();
    if (_generation == null) {
      throw StateError('attach before sending client-scoped commands');
    }
    final PlaylistDirectoryPageResult first;
    try {
      first = await _playlistDirectoryPage(session, start: '0');
    } on BridgeErrorException catch (error) {
      if (error.code != 'unknown_op') rethrow;
      return playlistList();
    }
    final total = BigInt.parse(first.total).toInt();
    final playlists = <PlaylistSummary>[...first.rows];
    final seen = <String>{...first.rows.map((row) => row.id)};
    var hasMore = first.hasMore;
    var pages = 1;
    while (hasMore) {
      if (pages >= _maxPagedPages) {
        throw BridgeProtocolException(
          'playlist.directory_page exceeded $_maxPagedPages pages without '
          'completing',
        );
      }
      if (playlists.length >= total) {
        throw BridgeProtocolException(
          'playlist.directory_page has_more past announced total '
          '${first.total}',
        );
      }
      final next = await _playlistDirectoryPage(
        session,
        start: playlists.length.toString(),
        revision: first.revision,
      );
      pages += 1;
      if (next.revision != first.revision) {
        throw BridgeProtocolException(
          'playlist.directory_page revision ${first.revision} changed to '
          '${next.revision} mid-walk',
        );
      }
      if (next.total != first.total) {
        throw BridgeProtocolException(
          'playlist.directory_page total ${first.total} changed to '
          '${next.total} mid-walk',
        );
      }
      for (final row in next.rows) {
        if (!seen.add(row.id)) {
          throw BridgeProtocolException(
            'playlist.directory_page returned duplicate playlist ${row.id} '
            'across pages',
          );
        }
        playlists.add(row);
      }
      hasMore = next.hasMore;
    }
    if (playlists.length != total) {
      throw BridgeProtocolException(
        'playlist.directory_page walked ${playlists.length} rows but '
        'announced total ${first.total}',
      );
    }
    return PlaylistListResult(playlists: playlists);
  }

  /// Sends one `playlist.directory_page` request and validates the reply.
  Future<PlaylistDirectoryPageResult> _playlistDirectoryPage(
    String session, {
    required String start,
    String? revision,
  }) async {
    _validateU64(start, 'start');
    if (revision != null) _validateU64(revision, 'revision');
    PlaylistDirectoryPageResult? result;
    await _send(
      'playlist.directory_page',
      <String, Object?>{
        'start': start,
        'limit': _pagedLimit,
        if (revision != null) 'revision': revision,
      },
      withClient: true,
      check: (reply, _) {
        result = _checkedPlaylistDirectoryPageResult(reply);
      },
    );
    return result!;
  }

  /// Reads one revision-fenced page of occurrences for [playlist] through API
  /// v1 `playlist.page`. Requires a prior [attach].
  Future<PlaylistPageResult> playlistPage({
    required String playlist,
    required String revision,
    required String start,
    required String limit,
  }) async {
    _validateU64(playlist, 'playlist');
    _validateU64(revision, 'revision');
    _validateU64(start, 'start');
    _validateU64(limit, 'limit');
    final session = _requireSession();
    if (_generation == null) {
      throw StateError('attach before sending client-scoped commands');
    }
    PlaylistPageResult? result;
    await _send(
      'playlist.page',
      <String, Object?>{
        'playlist': playlist,
        'revision': revision,
        'start': start,
        'limit': limit,
      },
      withClient: true,
      check: (reply, _) {
        result = _checkedPlaylistPageResult(reply, session);
      },
    );
    return result!;
  }

  /// Creates a new playlist named [name] through API v1 `playlist.create`.
  /// Blank names are refused `invalid_name`. Requires a prior [attach].
  Future<PlaylistCreateResult> createPlaylist(String name) async {
    _requireSession();
    if (_generation == null) {
      throw StateError('attach before sending client-scoped commands');
    }
    PlaylistCreateResult? result;
    await _send(
      'playlist.create',
      <String, Object?>{'name': name},
      withClient: true,
      check: (reply, events) {
        result = _checkedPlaylistCreateResult(reply, events);
      },
    );
    return result!;
  }

  /// Renames [playlist] at [revision] to [name] through API v1
  /// `playlist.rename`. Requires a prior [attach].
  Future<PlaylistRenameResult> renamePlaylist({
    required String playlist,
    required String name,
    required String revision,
  }) async {
    _validateU64(playlist, 'playlist');
    _validateU64(revision, 'revision');
    _requireSession();
    if (_generation == null) {
      throw StateError('attach before sending client-scoped commands');
    }
    PlaylistRenameResult? result;
    await _send(
      'playlist.rename',
      <String, Object?>{
        'playlist': playlist,
        'name': name,
        'revision': revision,
      },
      withClient: true,
      check: (reply, events) {
        result = _checkedPlaylistRenameResult(reply, events, playlist);
      },
    );
    return result!;
  }

  /// Appends [trackId] to [playlist] at [revision] through API v1
  /// `playlist.add`. Requires a prior [attach].
  Future<PlaylistAddResult> addPlaylistTrack({
    required String playlist,
    required String trackId,
    required String revision,
  }) async {
    _validateU64(playlist, 'playlist');
    _validateU64(trackId, 'trackId');
    _validateU64(revision, 'revision');
    final session = _requireSession();
    if (_generation == null) {
      throw StateError('attach before sending client-scoped commands');
    }
    PlaylistAddResult? result;
    await _send(
      'playlist.add',
      <String, Object?>{
        'playlist': playlist,
        'track_id': trackId,
        'revision': revision,
      },
      withClient: true,
      check: (reply, events) {
        result = _checkedPlaylistAddResult(
          reply,
          events,
          session,
          playlist,
          trackId,
        );
      },
    );
    return result!;
  }

  /// Removes occurrence [entry] from [playlist] at [revision] through API v1
  /// `playlist.remove`. Requires a prior [attach].
  Future<PlaylistRemoveResult> removePlaylistEntry({
    required String playlist,
    required LoadRef entry,
    required String revision,
  }) async {
    _validateU64(playlist, 'playlist');
    _validateU64(revision, 'revision');
    final session = _requireSession();
    if (_generation == null) {
      throw StateError('attach before sending client-scoped commands');
    }
    PlaylistRemoveResult? result;
    await _send(
      'playlist.remove',
      <String, Object?>{
        'playlist': playlist,
        'entry': <String, Object?>{
          'session': entry.session,
          'serial': entry.serial,
        },
        'revision': revision,
      },
      withClient: true,
      check: (reply, events) {
        result = _checkedPlaylistRemoveResult(
          reply,
          events,
          session,
          playlist,
          entry,
        );
      },
    );
    return result!;
  }

  /// Moves occurrence [entry] before [before] (or to the end when [before] is
  /// null) in [playlist] at [revision] through API v1 `playlist.move`.
  /// Requires a prior [attach].
  Future<PlaylistMoveResult> movePlaylistEntry({
    required String playlist,
    required LoadRef entry,
    LoadRef? before,
    required String revision,
  }) async {
    _validateU64(playlist, 'playlist');
    _validateU64(revision, 'revision');
    final session = _requireSession();
    if (_generation == null) {
      throw StateError('attach before sending client-scoped commands');
    }
    PlaylistMoveResult? result;
    await _send(
      'playlist.move',
      <String, Object?>{
        'playlist': playlist,
        'entry': <String, Object?>{
          'session': entry.session,
          'serial': entry.serial,
        },
        'before': before == null
            ? null
            : <String, Object?>{
                'session': before.session,
                'serial': before.serial,
              },
        'revision': revision,
      },
      withClient: true,
      check: (reply, events) {
        result = _checkedPlaylistMoveResult(
          reply,
          events,
          session,
          playlist,
          entry,
          before,
        );
      },
    );
    return result!;
  }

  /// Lists bookmarks (optionally filtered by [edition]) through API v1
  /// `bookmark.list`. Read-only; requires a prior [attach].
  Future<BookmarkListResult> bookmarkList({String? edition}) async {
    if (edition != null) _validateU64(edition, 'edition');
    _requireSession();
    if (_generation == null) {
      throw StateError('attach before sending client-scoped commands');
    }
    BookmarkListResult? result;
    await _send(
      'bookmark.list',
      <String, Object?>{if (edition != null) 'edition': edition},
      withClient: true,
      check: (reply, _) {
        result = _checkedBookmarkListResult(reply, edition);
      },
    );
    return result!;
  }

  /// Reads every bookmark (optionally filtered by [edition]) through API v1
  /// `bookmark.page`, aggregating bounded pages into one
  /// [BookmarkListResult]. Requires a prior [attach].
  ///
  /// The first page is requested without a revision; continuation pages carry
  /// the first page's `revision` so a concurrent bookmark mutation refuses
  /// the walk with `stale_revision` ([BridgeRefusedException]) instead of
  /// returning a torn read. Duplicate bookmark ids across pages, a revision
  /// or total change mid-walk, a row count that disagrees with the announced
  /// `total`, or more than [_maxPagedPages] pages raise
  /// [BridgeProtocolException]. When [edition] is supplied every page request
  /// carries the same edition filter and each row must match it.
  ///
  /// The only fallback is a host that answers the first page with a
  /// protocol-level `unknown_op` error (it predates `bookmark.page`): the
  /// client then delegates to [bookmarkList]. Any other failure propagates.
  Future<BookmarkListResult> bookmarkListPaged({String? edition}) async {
    if (edition != null) _validateU64(edition, 'edition');
    final session = _requireSession();
    if (_generation == null) {
      throw StateError('attach before sending client-scoped commands');
    }
    final BookmarkPageResult first;
    try {
      first = await _bookmarkPage(session, start: '0', edition: edition);
    } on BridgeErrorException catch (error) {
      if (error.code != 'unknown_op') rethrow;
      return bookmarkList(edition: edition);
    }
    final total = BigInt.parse(first.total).toInt();
    final bookmarks = <BookmarkRow>[...first.rows];
    final seen = <String>{...first.rows.map((row) => row.id)};
    var hasMore = first.hasMore;
    var pages = 1;
    while (hasMore) {
      if (pages >= _maxPagedPages) {
        throw BridgeProtocolException(
          'bookmark.page exceeded $_maxPagedPages pages without completing',
        );
      }
      if (bookmarks.length >= total) {
        throw BridgeProtocolException(
          'bookmark.page has_more past announced total ${first.total}',
        );
      }
      final next = await _bookmarkPage(
        session,
        start: bookmarks.length.toString(),
        revision: first.revision,
        edition: edition,
      );
      pages += 1;
      if (next.revision != first.revision) {
        throw BridgeProtocolException(
          'bookmark.page revision ${first.revision} changed to '
          '${next.revision} mid-walk',
        );
      }
      if (next.total != first.total) {
        throw BridgeProtocolException(
          'bookmark.page total ${first.total} changed to ${next.total} '
          'mid-walk',
        );
      }
      for (final row in next.rows) {
        if (!seen.add(row.id)) {
          throw BridgeProtocolException(
            'bookmark.page returned duplicate bookmark ${row.id} across pages',
          );
        }
        bookmarks.add(row);
      }
      hasMore = next.hasMore;
    }
    if (bookmarks.length != total) {
      throw BridgeProtocolException(
        'bookmark.page walked ${bookmarks.length} rows but announced total '
        '${first.total}',
      );
    }
    return BookmarkListResult(bookmarks: bookmarks);
  }

  /// Sends one `bookmark.page` request and validates the reply.
  Future<BookmarkPageResult> _bookmarkPage(
    String session, {
    required String start,
    String? revision,
    String? edition,
  }) async {
    _validateU64(start, 'start');
    if (revision != null) _validateU64(revision, 'revision');
    if (edition != null) _validateU64(edition, 'edition');
    BookmarkPageResult? result;
    await _send(
      'bookmark.page',
      <String, Object?>{
        'start': start,
        'limit': _pagedLimit,
        if (revision != null) 'revision': revision,
        if (edition != null) 'edition': edition,
      },
      withClient: true,
      check: (reply, _) {
        result = _checkedBookmarkPageResult(reply, edition);
      },
    );
    return result!;
  }

  /// Adds a passage (`section` + `offset`) or page (`page`) bookmark through
  /// API v1 `bookmark.add`. Requires a prior [attach]. A page bookmark may
  /// carry an optional fixed [layout] id (a canonical decimal string); the
  /// host treats an absent or zero layout as the default layout. [layout] is
  /// refused on a passage bookmark.
  Future<BookmarkAddResult> addBookmark({
    required String id,
    required String name,
    required String edition,
    String? section,
    String? offset,
    String? page,
    String? layout,
  }) async {
    _validateU64(id, 'id');
    _validateU64(edition, 'edition');
    if (page != null) {
      if (section != null || offset != null) {
        throw ArgumentError('addBookmark cannot mix page with section/offset');
      }
      _validateU64(page, 'page');
      if (layout != null) _validateU64(layout, 'layout');
    } else if (section != null && offset != null) {
      if (layout != null) {
        throw ArgumentError(
          'addBookmark cannot mix layout with section/offset',
        );
      }
      _validateU64(section, 'section');
      _validateU64(offset, 'offset');
    } else {
      throw ArgumentError(
        'addBookmark requires either page or both section and offset',
      );
    }
    _requireSession();
    if (_generation == null) {
      throw StateError('attach before sending client-scoped commands');
    }
    BookmarkAddResult? result;
    await _send(
      'bookmark.add',
      <String, Object?>{
        'id': id,
        'name': name,
        'edition': edition,
        if (page != null) 'page': page,
        if (layout != null) 'layout': layout,
        if (section != null) 'section': section,
        if (offset != null) 'offset': offset,
      },
      withClient: true,
      check: (reply, events) {
        result = _checkedBookmarkAddResult(reply, events, id, edition);
      },
    );
    return result!;
  }

  /// Removes bookmark [id] through API v1 `bookmark.remove`. Removing an
  /// absent bookmark returns `changed: false`. Requires a prior [attach].
  Future<BookmarkRemoveResult> removeBookmark(String id) async {
    _validateU64(id, 'id');
    _requireSession();
    if (_generation == null) {
      throw StateError('attach before sending client-scoped commands');
    }
    BookmarkRemoveResult? result;
    await _send(
      'bookmark.remove',
      <String, Object?>{'id': id},
      withClient: true,
      check: (reply, events) {
        result = _checkedBookmarkRemoveResult(reply, events, id);
      },
    );
    return result!;
  }

  /// Reads effective device settings through API v1 `settings.get`.
  /// Read-only; requires a prior [attach].
  Future<SettingsSnapshot> getSettings() async {
    _requireSession();
    if (_generation == null) {
      throw StateError('attach before sending client-scoped commands');
    }
    SettingsSnapshot? result;
    await _send(
      'settings.get',
      <String, Object?>{},
      withClient: true,
      check: (reply, _) {
        result = _checkedSettingsGetResult(reply);
      },
    );
    return result!;
  }

  /// Atomically updates device settings through API v1 `settings.set`.
  /// At least one field must be provided; [providerId] and [disabled] must be
  /// supplied together. Invalid language or region is refused
  /// `invalid_setting`. Requires a prior [attach].
  Future<SettingsSetResult> setSettings({
    String? language,
    String? theme,
    String? region,
    String? providerId,
    bool? disabled,
  }) async {
    if ((providerId == null) != (disabled == null)) {
      throw ArgumentError(
        'setSettings requires providerId and disabled together',
      );
    }
    if (providerId != null) _validateU64(providerId, 'providerId');
    if (theme != null && !_themes.contains(theme)) {
      throw ArgumentError.value(theme, 'theme', 'unsupported theme');
    }
    if (language == null &&
        theme == null &&
        region == null &&
        providerId == null) {
      throw ArgumentError('setSettings requires at least one setting field');
    }
    _requireSession();
    if (_generation == null) {
      throw StateError('attach before sending client-scoped commands');
    }
    SettingsSetResult? result;
    await _send(
      'settings.set',
      <String, Object?>{
        if (language != null) 'language': language,
        if (theme != null) 'theme': theme,
        if (region != null) 'region': region,
        if (providerId != null) 'provider_id': providerId,
        if (disabled != null) 'disabled': disabled,
      },
      withClient: true,
      check: (reply, events) {
        result = _checkedSettingsSetResult(
          reply,
          events,
          language: language,
          theme: theme,
          region: region,
          providerId: providerId,
          disabled: disabled,
        );
      },
    );
    return result!;
  }

  /// Registers a provider download through API v1 `download.start`. [job] and
  /// [sourceId] are host-minted canonical u64 identities, [item] is the
  /// downloaded track (any other kind is refused `invalid_item`), and
  /// [pluginId] and [providerId] are the provider identities the host
  /// persists for re-resolution. Requires a prior [attach].
  ///
  /// A fresh registration answers `active` with attempt serial 1 and emits a
  /// `started` download event; repeating the same identities is an idempotent
  /// no-op that reads back the current phase and attempt with no event.
  /// Identity collisions refuse `download_conflict`, and registering more
  /// than three unfinished jobs refuses `download_bound`
  /// ([BridgeRefusedException]).
  Future<DownloadStartResult> startDownload(
    String job,
    String sourceId,
    ItemRef item,
    String pluginId,
    String providerId,
  ) async {
    _validateU64(job, 'job');
    _validateU64(sourceId, 'sourceId');
    _validateU64(pluginId, 'pluginId');
    _validateU64(providerId, 'providerId');
    _requireSession();
    if (_generation == null) {
      throw StateError('attach before sending client-scoped commands');
    }
    DownloadStartResult? result;
    await _send(
      'download.start',
      <String, Object?>{
        'job': job,
        'source_id': sourceId,
        'item': <String, Object?>{'kind': item.kind, 'id': item.id},
        'plugin_id': pluginId,
        'provider_id': providerId,
      },
      withClient: true,
      check: (reply, events) {
        result = _checkedDownloadStartResult(
          reply,
          events,
          job,
          sourceId,
          item: item,
        );
      },
    );
    return result!;
  }

  /// Reads one bounded page of download jobs through API v1 `download.list`.
  /// Requires a prior [attach]. When [revision] is supplied and no longer
  /// matches the download revision, the host refuses `stale_revision`
  /// ([BridgeRefusedException]). Read-only: the reply carries no change and
  /// no events.
  Future<DownloadListResult> listDownloads(
    String start,
    String limit, {
    String? revision,
  }) async {
    _validateU64(start, 'start');
    _validateU64(limit, 'limit');
    if (revision != null) _validateU64(revision, 'revision');
    _requireSession();
    if (_generation == null) {
      throw StateError('attach before sending client-scoped commands');
    }
    DownloadListResult? result;
    await _send(
      'download.list',
      <String, Object?>{
        'start': start,
        'limit': limit,
        if (revision != null) 'revision': revision,
      },
      withClient: true,
      check: (reply, events) {
        result = _checkedDownloadListResult(reply, events, revision);
      },
    );
    return result!;
  }

  /// Pauses the download job [job] through API v1 `download.pause`, fenced on
  /// [sourceId] and the [attempt] ticket. Requires a prior [attach]; a
  /// mismatched ticket refuses `stale_attempt` and an unknown job refuses
  /// `missing_download` ([BridgeRefusedException]). Pause emits no wire
  /// event.
  Future<DownloadJobState> pauseDownload(
    String job,
    String sourceId,
    DownloadAttemptRef attempt,
  ) async {
    _validateU64(job, 'job');
    _validateU64(sourceId, 'sourceId');
    _requireSession();
    if (_generation == null) {
      throw StateError('attach before sending client-scoped commands');
    }
    DownloadJobState? result;
    await _send(
      'download.pause',
      _downloadTicketArgs(job, sourceId, attempt),
      withClient: true,
      check: (reply, events) {
        result = _checkedDownloadPauseResult(reply, events, job, 'download.pause');
      },
    );
    return result!;
  }

  /// Resumes the download job [job] through API v1 `download.resume`, fenced
  /// on [sourceId] and the [attempt] ticket. The reply carries a fresh
  /// attempt serial (D34); retag every later host callback with it. Requires
  /// a prior [attach]; refusals match [pauseDownload]. Resume emits no wire
  /// event.
  Future<DownloadJobState> resumeDownload(
    String job,
    String sourceId,
    DownloadAttemptRef attempt,
  ) async {
    _validateU64(job, 'job');
    _validateU64(sourceId, 'sourceId');
    _requireSession();
    if (_generation == null) {
      throw StateError('attach before sending client-scoped commands');
    }
    DownloadJobState? result;
    await _send(
      'download.resume',
      _downloadTicketArgs(job, sourceId, attempt),
      withClient: true,
      check: (reply, events) {
        result = _checkedDownloadPauseResult(
          reply,
          events,
          job,
          'download.resume',
        );
      },
    );
    return result!;
  }

  /// Cancels the download job [job] through API v1 `download.cancel`, fenced
  /// on [sourceId] and the [attempt] ticket. A transitioned cancel answers
  /// `cancelled` and emits a `cancelled` download event; a terminal repeat
  /// reads back the current phase, and an unknown job is an idempotent noop
  /// ([DownloadJobState.changed] is false). Requires a prior [attach]; a
  /// mismatched ticket refuses `stale_attempt`.
  Future<DownloadJobState> cancelDownload(
    String job,
    String sourceId,
    DownloadAttemptRef attempt,
  ) async {
    _validateU64(job, 'job');
    _validateU64(sourceId, 'sourceId');
    _requireSession();
    if (_generation == null) {
      throw StateError('attach before sending client-scoped commands');
    }
    DownloadJobState? result;
    await _send(
      'download.cancel',
      _downloadTicketArgs(job, sourceId, attempt),
      withClient: true,
      check: (reply, events) {
        result = _checkedDownloadJobPhaseResult(
          reply,
          events,
          job,
          'download.cancel',
          _downloadCancelledTransition,
        );
      },
    );
    return result!;
  }

  /// Restarts a dead download registration through API v1 `download.retry`
  /// with a fresh attempt on the same [job] and [sourceId] identities (D34).
  /// Requires a prior [attach]; an unknown job refuses `missing_download`, a
  /// mismatched source refuses `stale_attempt`, and identity collisions
  /// refuse `download_bound` or `download_conflict`
  /// ([BridgeRefusedException]). A restarted job emits a `started` download
  /// event; retrying a live registration is an idempotent no-op.
  Future<DownloadStartResult> retryDownload(String job, String sourceId) async {
    _validateU64(job, 'job');
    _validateU64(sourceId, 'sourceId');
    _requireSession();
    if (_generation == null) {
      throw StateError('attach before sending client-scoped commands');
    }
    DownloadStartResult? result;
    await _send(
      'download.retry',
      <String, Object?>{'job': job, 'source_id': sourceId},
      withClient: true,
      check: (reply, events) {
        result = _checkedDownloadStartResult(
          reply,
          events,
          job,
          sourceId,
          op: 'download.retry',
        );
      },
    );
    return result!;
  }

  /// Removes the download job [job] through API v1 `download.remove`, fenced
  /// on [sourceId] and the [attempt] ticket. A published copy is revoked
  /// (unlinking its source) before the registration retires, answering
  /// `revoked` with a `revoked` download event; an unknown or retired job is
  /// an idempotent noop ([DownloadJobState.changed] is false). Requires a
  /// prior [attach]; a mismatched ticket refuses `stale_attempt`.
  Future<DownloadJobState> removeDownload(
    String job,
    String sourceId,
    DownloadAttemptRef attempt,
  ) async {
    _validateU64(job, 'job');
    _validateU64(sourceId, 'sourceId');
    _requireSession();
    if (_generation == null) {
      throw StateError('attach before sending client-scoped commands');
    }
    DownloadJobState? result;
    await _send(
      'download.remove',
      _downloadTicketArgs(job, sourceId, attempt),
      withClient: true,
      check: (reply, events) {
        result = _checkedDownloadJobPhaseResult(
          reply,
          events,
          job,
          'download.remove',
          _downloadRevokedTransition,
        );
      },
    );
    return result!;
  }

  /// Pumps one native transfer callback into the download job [job] through
  /// API v1 `download.event`, fenced on [sourceId] and the [attempt] ticket.
  /// [event] is one of `progress` (requires [bytes]), `complete`, `verified`,
  /// `verification_failed` or `failed` (requires [error]); any other name or
  /// field combination is refused `invalid_event`
  /// ([BridgeRefusedException]). Stale, foreign, duplicate or out-of-phase
  /// events are silent noops ([DownloadEventResult.changed] is false).
  /// `verified` and `failed` transitions emit a download event. Requires a
  /// prior [attach].
  Future<DownloadEventResult> pumpDownloadEvent(
    String job,
    String sourceId,
    DownloadAttemptRef attempt,
    String event, {
    String? bytes,
    String? error,
  }) async {
    _validateU64(job, 'job');
    _validateU64(sourceId, 'sourceId');
    if (bytes != null) _validateU64(bytes, 'bytes');
    _requireSession();
    if (_generation == null) {
      throw StateError('attach before sending client-scoped commands');
    }
    DownloadEventResult? result;
    await _send(
      'download.event',
      <String, Object?>{
        'job': job,
        'source_id': sourceId,
        'attempt': <String, Object?>{
          'job': attempt.job,
          'serial': attempt.serial,
        },
        'event': event,
        if (bytes != null) 'bytes': bytes,
        if (error != null) 'error': error,
      },
      withClient: true,
      check: (reply, events) {
        result = _checkedDownloadPumpResult(reply, events, job);
      },
    );
    return result!;
  }

  /// Re-registers a host-re-verified published copy through API v1
  /// `download.restore` after a cold restart (D59), relinking the download
  /// source for [item] (track-only; other kinds refuse `invalid_item`).
  /// Requires a prior [attach]; a copy owned by another item or an in-flight
  /// registration refuses `download_conflict` ([BridgeRefusedException]).
  /// The reply phase is always `published` and a fresh registration emits a
  /// `published` download event.
  Future<DownloadRestoreResult> restoreDownload(
    String job,
    String sourceId,
    ItemRef item,
  ) async {
    _validateU64(job, 'job');
    _validateU64(sourceId, 'sourceId');
    _requireSession();
    if (_generation == null) {
      throw StateError('attach before sending client-scoped commands');
    }
    DownloadRestoreResult? result;
    await _send(
      'download.restore',
      <String, Object?>{
        'job': job,
        'source_id': sourceId,
        'item': <String, Object?>{'kind': item.kind, 'id': item.id},
      },
      withClient: true,
      check: (reply, events) {
        result = _checkedDownloadRestoreResult(reply, events, job, sourceId, item);
      },
    );
    return result!;
  }

  /// Begins a local file verification through API v1 `local_file.begin` for
  /// the host-minted [fileId] and [item] (track-only; other kinds refuse
  /// `invalid_item`). The reply mints a fresh single-use verification ticket
  /// bound to the session scope and file identity (D34/D49); pass it to
  /// [verifyLocalFile]. A repeat begin on the same file retires the previous
  /// ticket. Requires a prior [attach]; an exhausted serial space refuses
  /// `verification_exhausted` ([BridgeRefusedException]). Emits no wire
  /// event.
  Future<LocalFileBeginResult> beginLocalFile(
    String fileId,
    ItemRef item,
  ) async {
    _validateU64(fileId, 'fileId');
    _requireSession();
    if (_generation == null) {
      throw StateError('attach before sending client-scoped commands');
    }
    LocalFileBeginResult? result;
    await _send(
      'local_file.begin',
      <String, Object?>{
        'file_id': fileId,
        'item': <String, Object?>{'kind': item.kind, 'id': item.id},
      },
      withClient: true,
      check: (reply, events) {
        result = _checkedLocalFileBeginResult(reply, events, fileId);
      },
    );
    return result!;
  }

  /// Verifies a pending local file through API v1 `local_file.verified`,
  /// consuming the single-use [verification] ticket minted by
  /// [beginLocalFile] and linking `Source.File(fileId)` to the begun item
  /// (D31/D49). Requires a prior [attach]; a retired, replayed, foreign or
  /// mismatched ticket refuses `stale_verification`, and a file source
  /// already linked to a different item refuses `source_conflict` while
  /// preserving the current owner ([BridgeRefusedException]). Emits no wire
  /// event.
  Future<LocalFileLinkResult> verifyLocalFile(
    String fileId,
    LocalFileVerification verification,
  ) async {
    _validateU64(fileId, 'fileId');
    _requireSession();
    if (_generation == null) {
      throw StateError('attach before sending client-scoped commands');
    }
    LocalFileLinkResult? result;
    await _send(
      'local_file.verified',
      <String, Object?>{
        'file_id': fileId,
        'verification': <String, Object?>{
          'session': verification.session,
          'serial': verification.serial,
        },
      },
      withClient: true,
      check: (reply, events) {
        result = _checkedLocalFileLinkResult(
          reply,
          events,
          fileId,
          'local_file.verified',
        );
      },
    );
    return result!;
  }

  /// Revokes the local file [fileId] through API v1 `local_file.revoke`,
  /// unlinking `Source.File(fileId)` and dropping any pending verification.
  /// An unknown file ID is an idempotent noop that still replies the file
  /// identity. Requires a prior [attach]. Emits no wire event. Returns the
  /// host-confirmed canonical file identity.
  Future<String> revokeLocalFile(String fileId) async {
    _validateU64(fileId, 'fileId');
    _requireSession();
    if (_generation == null) {
      throw StateError('attach before sending client-scoped commands');
    }
    String? result;
    await _send(
      'local_file.revoke',
      <String, Object?>{'file_id': fileId},
      withClient: true,
      check: (reply, events) {
        result = _checkedLocalFileIdResult(
          reply,
          events,
          fileId,
          'local_file.revoke',
        );
      },
    );
    return result!;
  }

  /// Removes the local file [fileId] through API v1 `local_file.remove`, the
  /// core alias of [revokeLocalFile]. Requires a prior [attach]. Emits no
  /// wire event. Returns the host-confirmed canonical file identity.
  Future<String> removeLocalFile(String fileId) async {
    _validateU64(fileId, 'fileId');
    _requireSession();
    if (_generation == null) {
      throw StateError('attach before sending client-scoped commands');
    }
    String? result;
    await _send(
      'local_file.remove',
      <String, Object?>{'file_id': fileId},
      withClient: true,
      check: (reply, events) {
        result = _checkedLocalFileIdResult(
          reply,
          events,
          fileId,
          'local_file.remove',
        );
      },
    );
    return result!;
  }

  /// Re-registers a host-re-verified published copy through API v1
  /// `local_file.restore` after a cold restart (D59), linking
  /// `Source.File(fileId)` to [item] in one op (track-only; other kinds
  /// refuse `invalid_item`). Idempotent when the file is already linked to
  /// the same item. Requires a prior [attach]; a file source owned by a
  /// different item refuses `source_conflict`
  /// ([BridgeRefusedException]). Emits no wire event.
  Future<LocalFileLinkResult> restoreLocalFile(
    String fileId,
    ItemRef item,
  ) async {
    _validateU64(fileId, 'fileId');
    _requireSession();
    if (_generation == null) {
      throw StateError('attach before sending client-scoped commands');
    }
    LocalFileLinkResult? result;
    await _send(
      'local_file.restore',
      <String, Object?>{
        'file_id': fileId,
        'item': <String, Object?>{'kind': item.kind, 'id': item.id},
      },
      withClient: true,
      check: (reply, events) {
        result = _checkedLocalFileLinkResult(
          reply,
          events,
          fileId,
          'local_file.restore',
        );
      },
    );
    return result!;
  }

  /// Reads one bounded page of linked local files through API v1
  /// `local_file.list`, rows sorted ascending by file ID. Requires a prior
  /// [attach]. When [revision] is supplied and no longer matches the local
  /// file revision, the host refuses `stale_revision`
  /// ([BridgeRefusedException]). Read-only: the reply carries no change and
  /// no events.
  Future<LocalFileListResult> listLocalFiles({
    required String start,
    required String limit,
    String? revision,
  }) async {
    _validateU64(start, 'start');
    _validateU64(limit, 'limit');
    if (revision != null) _validateU64(revision, 'revision');
    _requireSession();
    if (_generation == null) {
      throw StateError('attach before sending client-scoped commands');
    }
    LocalFileListResult? result;
    await _send(
      'local_file.list',
      <String, Object?>{
        'start': start,
        'limit': limit,
        if (revision != null) 'revision': revision,
      },
      withClient: true,
      check: (reply, events) {
        result = _checkedLocalFileListResult(reply, events, revision);
      },
    );
    return result!;
  }

  Future<void> _establish(String session) async {
    _validateU64(session, 'session');
    _epoch += 1;
    final epoch = _epoch;
    _retireAll('reconnected');
    _session = session;
    _generation = null;
    _lastEventSeq = null;
    try {
      await _send(
        'hello',
        <String, Object?>{},
        withClient: false,
        check: (reply, _) => _expectApplied(reply),
      );
    } catch (error) {
      // A concurrent reconnect or detach already moved the client on.
      if (epoch == _epoch) {
        _session = null;
        _generation = null;
        _lastEventSeq = null;
      }
      rethrow;
    }
  }

  String _requireSession() {
    final session = _session;
    if (session == null) throw StateError('client is detached');
    return session;
  }

  /// Allocates the next request id from the shared counter when one was
  /// provided, else from the private per-client counter. Allocation and the
  /// subsequent transport call happen in one synchronous segment, so id order
  /// matches the host's arrival order.
  BigInt _takeId() {
    final shared = _ids;
    if (shared != null) return shared.take();
    final id = _nextId;
    _nextId = _nextId + BigInt.one;
    return id;
  }

  Future<Map<String, Object?>> _send(
    String op,
    Map<String, Object?> args, {
    required bool withClient,
    _ReplyCheck? check,
  }) async {
    final session = _session;
    if (session == null) throw StateError('client is detached');
    final generation = _generation;
    if (withClient && generation == null) {
      throw StateError('client is not attached');
    }
    final id = _takeId();
    final command = <String, Object?>{
      'v': 1,
      'kind': 'command',
      'id': id.toString(),
      'session': session,
      if (withClient)
        'client': <String, Object?>{
          'session': session,
          'generation': generation,
        },
      'op': op,
      'args': args,
    };
    final pending = _Pending(id);
    _pending[id] = pending;
    final Future<List<String>> exchange;
    try {
      exchange = _exchange(jsonEncode(command));
    } catch (error) {
      _pending.remove(id);
      throw BridgeTransportException(error);
    }
    exchange.then<void>(
      (lines) => _handleLines(session, id, lines, check),
      onError: (Object error) => _handleTransportError(id, error),
    );
    try {
      return await pending.completer.future.timeout(_timeout);
    } on TimeoutException {
      // Late lines for a timed-out request are dropped.
      _pending.remove(id);
      rethrow;
    }
  }

  void _handleLines(
    String session,
    BigInt id,
    List<String> lines,
    _ReplyCheck? check,
  ) {
    final pending = _pending[id];
    if (pending == null) return; // Retired or timed out: drop late lines.
    try {
      Map<String, Object?>? reply;
      final events = <Map<String, Object?>>[];
      for (final line in lines) {
        final Map<String, Object?> envelope;
        try {
          envelope = decodeReply(line);
        } on FormatException catch (error) {
          throw BridgeProtocolException(
            'malformed response line: ${error.message}',
          );
        }
        if (envelope['session'] != session) {
          throw BridgeProtocolException(
            'response session ${envelope['session']} does not match '
            'request session $session',
          );
        }
        if (envelope['kind'] == 'event') {
          events.add(envelope);
          continue;
        }
        final replyId = envelope['id'];
        if (replyId is! String || replyId != id.toString()) {
          throw BridgeProtocolException(
            'response id $replyId does not match request id $id',
          );
        }
        if (reply != null) {
          throw BridgeProtocolException('multiple replies for request $id');
        }
        reply = envelope;
      }
      if (reply == null) {
        throw BridgeProtocolException('missing reply for request $id');
      }
      BigInt? lastSeq = _lastEventSeq;
      for (final event in events) {
        final seq = BigInt.parse(event['seq'] as String);
        if (lastSeq != null && seq <= lastSeq) {
          throw BridgeProtocolException(
            'event seq $seq does not increase past $lastSeq',
          );
        }
        lastSeq = seq;
      }
      // Validate the command result before any event is emitted or any client
      // state mutates; a throwing check fails the request and suppresses every
      // event that arrived with it.
      final validate = check;
      if (validate != null) {
        validate(reply, events);
      }
      _pending.remove(id);
      _lastEventSeq = lastSeq;
      final onEvent = _onEvent;
      for (final event in events) {
        final bridgeEvent = BridgeEvent(
          seq: event['seq'] as String,
          change: (event['change'] as Map).cast<String, Object?>(),
        );
        if (onEvent != null) {
          onEvent(bridgeEvent);
        }
        if (!_eventController.isClosed) {
          _eventController.add(bridgeEvent);
        }
      }
      pending.completer.complete(reply);
    } catch (error) {
      _pending.remove(id);
      if (!pending.completer.isCompleted) {
        pending.completer.completeError(error);
      }
    }
  }

  void _handleTransportError(BigInt id, Object error) {
    final pending = _pending.remove(id);
    if (pending != null && !pending.completer.isCompleted) {
      pending.completer.completeError(BridgeTransportException(error));
    }
  }

  void _retireAll(String reason) {
    final pending = _pending.values.toList();
    _pending.clear();
    for (final entry in pending) {
      if (!entry.completer.isCompleted) {
        entry.completer.completeError(
          BridgeRetiredException('request ${entry.id} retired: $reason'),
        );
      }
    }
  }

  Map<String, Object?> _expectApplied(Map<String, Object?> reply) {
    if (reply['kind'] == 'error') {
      throw BridgeErrorException(
        reply['error'] as String,
        reply['id'] as String?,
      );
    }
    switch (reply['status']) {
      case 'applied':
        return reply;
      case 'refused':
        throw BridgeRefusedException(reply['refusal'] as String);
      case 'failed':
        throw BridgeFailedException(reply['error'] as String);
      default:
        throw BridgeProtocolException(
          'unsupported result status ${reply['status']}',
        );
    }
  }

  /// Parses and validates a whole attach reply. Every field is checked before
  /// the caller mutates the stored generation, so a malformed reply leaves the
  /// client unattached.
  AttachSnapshot _parseAttachSnapshot(
    Map<String, Object?> reply,
    String session,
  ) {
    final applied = _expectApplied(reply);
    final value = applied['value'];
    if (value is! Map) {
      throw BridgeProtocolException('attach reply carries no attach value');
    }
    final map = value.cast<String, Object?>();
    final client = map['client'];
    if (client is! Map) {
      throw BridgeProtocolException('attach value carries no client');
    }
    final clientMap = client.cast<String, Object?>();
    if (clientMap['session'] != session) {
      throw BridgeProtocolException(
        'attach client session ${clientMap['session']} does not match $session',
      );
    }
    final generation = clientMap['generation'];
    if (generation is! String) {
      throw BridgeProtocolException('attach client generation is not a string');
    }
    final favorite = map['favorite'];
    if (favorite is! bool) {
      throw BridgeProtocolException('attach favorite is not a boolean');
    }
    final active = map['active'];
    final playing = map['playing'];
    return AttachSnapshot(
      session: session,
      generation: generation,
      active: active == null ? null : _parseActive(active, session),
      playing: playing == null ? null : _parseItem(playing, 'attach.playing'),
      favorite: favorite,
    );
  }

  ActivePlayback _parseActive(Object? value, String session) {
    if (value is! Map) {
      throw BridgeProtocolException('attach active is not an object');
    }
    final map = value.cast<String, Object?>();
    final load = map['load'];
    if (load is! Map) {
      throw BridgeProtocolException('attach active load is not an object');
    }
    final loadMap = load.cast<String, Object?>();
    final loadSession = loadMap['session'];
    final serial = loadMap['serial'];
    final positionMs = map['position_ms'];
    if (loadSession is! String || serial is! String || positionMs is! String) {
      throw BridgeProtocolException('attach active fields are not strings');
    }
    if (loadSession != session) {
      throw BridgeProtocolException(
        'attach active load session $loadSession does not match $session',
      );
    }
    return ActivePlayback(LoadRef(loadSession, serial), positionMs);
  }

  /// Validates a favorite.set reply and the events arriving with it. The reply
  /// change and every favorite event must carry [item]; anything else fails
  /// the request before any event is emitted.
  FavoriteResult _checkedFavoriteResult(
    Map<String, Object?> reply,
    List<Map<String, Object?>> events,
    ItemRef item,
  ) {
    final applied = _expectApplied(reply);
    final change = applied['change'];
    var result = const FavoriteResult(changed: false);
    if (change != null) {
      if (change is! Map) {
        throw BridgeProtocolException('favorite.set change is not an object');
      }
      final changeMap = change.cast<String, Object?>();
      if (changeMap['kind'] != 'favorite') {
        throw BridgeProtocolException(
          'favorite.set returned change kind ${changeMap['kind']}',
        );
      }
      final changed = _parseItem(changeMap['item'], 'favorite.set.change.item');
      if (changed.kind != item.kind || changed.id != item.id) {
        throw BridgeProtocolException(
          'favorite.set changed $changed, expected $item',
        );
      }
      result = FavoriteResult(changed: true, item: changed);
    }
    for (final event in events) {
      final eventMap = (event['change'] as Map).cast<String, Object?>();
      if (eventMap['kind'] != 'favorite') continue;
      final changed = _parseItem(eventMap['item'], 'event.change.item');
      if (changed.kind != item.kind || changed.id != item.id) {
        throw BridgeProtocolException(
          'favorite event changed $changed, expected $item',
        );
      }
    }
    return result;
  }

  /// Validates a save.set reply and the events arriving with it. The reply
  /// change and every save event must carry [item], and an applied change
  /// kind must match the requested [value]; anything else fails the request
  /// before any event is emitted.
  SaveResult _checkedSaveResult(
    Map<String, Object?> reply,
    List<Map<String, Object?>> events,
    ItemRef item,
    bool value,
  ) {
    final applied = _expectApplied(reply);
    final change = applied['change'];
    var result = const SaveResult(changed: false);
    if (change != null) {
      if (change is! Map) {
        throw BridgeProtocolException('save.set change is not an object');
      }
      final changeMap = change.cast<String, Object?>();
      final kind = changeMap['kind'];
      final expected = value ? 'saved' : 'unsaved';
      if (kind != expected) {
        throw BridgeProtocolException(
          'save.set returned change kind $kind, expected $expected',
        );
      }
      final changed = _parseItem(changeMap['item'], 'save.set.change.item');
      if (changed.kind != item.kind || changed.id != item.id) {
        throw BridgeProtocolException('save.set changed $changed, expected $item');
      }
      result = SaveResult(changed: true, item: changed, saved: kind == 'saved');
    }
    for (final event in events) {
      final eventMap = (event['change'] as Map).cast<String, Object?>();
      final kind = eventMap['kind'];
      if (kind != 'saved' && kind != 'unsaved') continue;
      if (kind != (value ? 'saved' : 'unsaved')) {
        throw BridgeProtocolException(
          'save event kind $kind does not match the requested value',
        );
      }
      final changed = _parseItem(eventMap['item'], 'event.change.item');
      if (changed.kind != item.kind || changed.id != item.id) {
        throw BridgeProtocolException(
          'save event changed $changed, expected $item',
        );
      }
    }
    return result;
  }

  /// Validates a playback transport reply and the events arriving with it.
  /// Every playback event must carry the same transition as the reply change;
  /// a mismatch fails the request before any event is emitted. Active loads
  /// must belong to the connection [session].
  PlaybackResult _checkedPlaybackResult(
    Map<String, Object?> reply,
    List<Map<String, Object?>> events,
    String session,
  ) {
    final applied = _expectApplied(reply);
    final change = applied['change'];
    PlaybackResult? expected;
    if (change != null) {
      expected = _parsePlaybackChange(change, 'playback.change', session);
    }
    for (final event in events) {
      final eventMap = (event['change'] as Map).cast<String, Object?>();
      if (eventMap['kind'] != 'playback') continue;
      final parsed = _parsePlaybackChange(eventMap, 'event.change', session);
      if (expected != null && !_playbackEquals(parsed, expected)) {
        throw BridgeProtocolException(
          'playback event does not match the reply transition',
        );
      }
    }
    return expected ?? const PlaybackResult(changed: false);
  }

  /// Parses one `playback` change object: `playing` is null or an item,
  /// `active` is null or a load with its position on the connection session.
  PlaybackResult _parsePlaybackChange(
    Object? value,
    String path,
    String session,
  ) {
    if (value is! Map) {
      throw BridgeProtocolException('$path is not an object');
    }
    final map = value.cast<String, Object?>();
    if (map['kind'] != 'playback') {
      throw BridgeProtocolException('$path has kind ${map['kind']}');
    }
    final playingRaw = map['playing'];
    final activeRaw = map['active'];
    ItemRef? playing;
    ActivePlayback? active;
    if (playingRaw != null) {
      playing = _parseItem(playingRaw, '$path.playing');
    }
    if (activeRaw != null) {
      if (activeRaw is! Map) {
        throw BridgeProtocolException('$path.active is not an object');
      }
      final activeMap = activeRaw.cast<String, Object?>();
      final load = _parseLoad(activeMap['load'], '$path.active.load');
      if (load.session != session) {
        throw BridgeProtocolException(
          '$path.active load session ${load.session} does not match $session',
        );
      }
      final positionMs = activeMap['position_ms'];
      if (positionMs is! String) {
        throw BridgeProtocolException(
          '$path.active position_ms is not a string',
        );
      }
      active = ActivePlayback(load, positionMs);
    }
    return PlaybackResult(changed: true, playing: playing, active: active);
  }

  bool _playbackEquals(PlaybackResult a, PlaybackResult b) {
    if (a.playing?.kind != b.playing?.kind || a.playing?.id != b.playing?.id) {
      return false;
    }
    if (a.active?.load != b.active?.load) return false;
    if (a.active?.positionMs != b.active?.positionMs) return false;
    return true;
  }

  /// Validates a seek reply and any position events arriving with it.
  SeekResult _checkedSeekResult(
    Map<String, Object?> reply,
    List<Map<String, Object?>> events,
    LoadRef load,
    String targetMs,
  ) {
    final applied = _expectApplied(reply);
    if (applied['change'] != null) {
      throw BridgeProtocolException(
        'seek returned unexpected change ${applied['change']}',
      );
    }
    final value = applied['value'];
    if (value is! Map) {
      throw BridgeProtocolException('seek reply carries no seek value');
    }
    final map = value.cast<String, Object?>();
    final replyLoad = _parseLoad(map['load'], 'seek.value.load');
    final replyTarget = map['target_ms'];
    final serial = map['serial'];
    if (replyTarget is! String || serial is! String) {
      throw BridgeProtocolException('seek value fields are not strings');
    }
    if (replyLoad != load) {
      throw BridgeProtocolException(
        'seek reply load $replyLoad does not match $load',
      );
    }
    if (replyTarget != targetMs) {
      throw BridgeProtocolException(
        'seek reply target $replyTarget does not match $targetMs',
      );
    }
    var confirmed = false;
    for (final event in events) {
      final eventMap = (event['change'] as Map).cast<String, Object?>();
      if (eventMap['kind'] != 'position') continue;
      final eventLoad = _parseLoad(eventMap['load'], 'event.change.load');
      if (eventLoad != load) {
        throw BridgeProtocolException(
          'position event load $eventLoad does not match $load',
        );
      }
      final eventSerial = eventMap['seek_serial'];
      if (eventSerial != null) {
        if (eventSerial != serial) {
          throw BridgeProtocolException(
            'position event seek_serial $eventSerial does not match $serial',
          );
        }
        confirmed = true;
      }
    }
    return SeekResult(
      load: replyLoad,
      targetMs: replyTarget,
      serial: serial,
      confirmed: confirmed,
    );
  }

  /// Validates a position reply and any position events arriving with it.
  PositionResult _checkedPositionResult(
    Map<String, Object?> reply,
    List<Map<String, Object?>> events,
    LoadRef load,
  ) {
    final applied = _expectApplied(reply);
    final change = applied['change'];
    var result = const PositionResult(changed: false);
    if (change != null) {
      if (change is! Map) {
        throw BridgeProtocolException('position change is not an object');
      }
      final changeMap = change.cast<String, Object?>();
      if (changeMap['kind'] != 'position') {
        throw BridgeProtocolException(
          'position returned change kind ${changeMap['kind']}',
        );
      }
      final changedLoad = _parseLoad(changeMap['load'], 'position.change.load');
      if (changedLoad != load) {
        throw BridgeProtocolException(
          'position changed $changedLoad, expected $load',
        );
      }
      result = PositionResult(changed: true, load: changedLoad);
    }
    for (final event in events) {
      final eventMap = (event['change'] as Map).cast<String, Object?>();
      if (eventMap['kind'] != 'position') continue;
      final eventLoad = _parseLoad(eventMap['load'], 'event.change.load');
      if (eventLoad != load) {
        throw BridgeProtocolException(
          'position event load $eventLoad does not match $load',
        );
      }
    }
    return result;
  }

  /// Validates a `queue.list` reply. Every occurrence entry, the selected
  /// entry (if present), and the active playback load (if present) must belong
  /// to the connection [session]. The optional `shuffle` and `repeat` value
  /// keys, present when the request carried `includeMode`, must carry a
  /// boolean and a supported repeat mode.
  QueueListResult _checkedQueueListResult(
    Map<String, Object?> reply,
    String session,
  ) {
    final applied = _expectApplied(reply);
    if (applied['change'] != null) {
      throw BridgeProtocolException(
        'queue.list returned unexpected change ${applied['change']}',
      );
    }
    final value = applied['value'];
    if (value is! Map) {
      throw BridgeProtocolException('queue.list reply carries no value');
    }
    final map = value.cast<String, Object?>();
    final rawEntries = map['entries'];
    if (rawEntries is! List) {
      throw BridgeProtocolException('queue.list value carries no entries');
    }
    final entries = <QueueRow>[];
    for (var i = 0; i < rawEntries.length; i++) {
      final raw = rawEntries[i];
      if (raw is! Map) {
        throw BridgeProtocolException('queue.list.entries[$i] is not an object');
      }
      final rowMap = raw.cast<String, Object?>();
      final entry = _parseLoad(rowMap['entry'], 'queue.list.entries[$i].entry');
      if (entry.session != session) {
        throw BridgeProtocolException(
          'queue.list entry session ${entry.session} does not match $session',
        );
      }
      final trackId = rowMap['track_id'];
      if (trackId is! String) {
        throw BridgeProtocolException(
          'queue.list.entries[$i].track_id is not a string',
        );
      }
      entries.add(QueueRow(entry: entry, trackId: trackId));
    }
    final selectedRaw = map['selected'];
    LoadRef? selected;
    if (selectedRaw != null) {
      selected = _parseLoad(selectedRaw, 'queue.list.selected');
      if (selected.session != session) {
        throw BridgeProtocolException(
          'queue.list selected session ${selected.session} does not match $session',
        );
      }
    }
    final activeRaw = map['active'];
    final active = activeRaw == null ? null : _parseActive(activeRaw, session);
    final rawShuffle = map['shuffle'];
    if (rawShuffle != null && rawShuffle is! bool) {
      throw BridgeProtocolException('queue.list shuffle is not a boolean');
    }
    final rawRepeat = map['repeat'];
    if (rawRepeat != null &&
        (rawRepeat is! String || !_repeatModes.contains(rawRepeat))) {
      throw BridgeProtocolException(
        'queue.list repeat is not a supported mode',
      );
    }
    return QueueListResult(
      entries: entries,
      selected: selected,
      active: active,
      shuffle: rawShuffle as bool?,
      repeat: rawRepeat as String?,
    );
  }

  /// Validates a `queue.page` reply. Every occurrence row, the selected entry
  /// (if present), and the active playback load (if present) must belong to
  /// the connection [session]. The revision, total, and has_more fields must
  /// be well-formed; optional shuffle and repeat modes must carry a boolean
  /// and a supported repeat mode.
  QueuePageResult _checkedQueuePageResult(
    Map<String, Object?> reply,
    String session,
  ) {
    final applied = _expectApplied(reply);
    if (applied['change'] != null) {
      throw BridgeProtocolException(
        'queue.page returned unexpected change ${applied['change']}',
      );
    }
    final value = applied['value'];
    if (value is! Map) {
      throw BridgeProtocolException('queue.page reply carries no value');
    }
    final map = value.cast<String, Object?>();
    final revision = map['revision'];
    final total = map['total'];
    final hasMore = map['has_more'];
    final rawRows = map['rows'];
    if (revision is! String ||
        total is! String ||
        hasMore is! bool ||
        rawRows is! List) {
      throw BridgeProtocolException('queue.page value has bad fields');
    }
    final rows = <QueueRow>[];
    for (var i = 0; i < rawRows.length; i++) {
      final raw = rawRows[i];
      if (raw is! Map) {
        throw BridgeProtocolException('queue.page.rows[$i] is not an object');
      }
      final rowMap = raw.cast<String, Object?>();
      final entry = _parseLoad(rowMap['entry'], 'queue.page.rows[$i].entry');
      if (entry.session != session) {
        throw BridgeProtocolException(
          'queue.page row entry $entry does not match session $session',
        );
      }
      final trackId = rowMap['track_id'];
      if (trackId is! String) {
        throw BridgeProtocolException(
          'queue.page.rows[$i].track_id is not a string',
        );
      }
      rows.add(QueueRow(entry: entry, trackId: trackId));
    }
    final selectedRaw = map['selected'];
    LoadRef? selected;
    if (selectedRaw != null) {
      selected = _parseLoad(selectedRaw, 'queue.page.selected');
      if (selected.session != session) {
        throw BridgeProtocolException(
          'queue.page selected session ${selected.session} does not match $session',
        );
      }
    }
    final activeRaw = map['active'];
    final active = activeRaw == null ? null : _parseActive(activeRaw, session);
    final rawShuffle = map['shuffle'];
    if (rawShuffle != null && rawShuffle is! bool) {
      throw BridgeProtocolException('queue.page shuffle is not a boolean');
    }
    final rawRepeat = map['repeat'];
    if (rawRepeat != null &&
        (rawRepeat is! String || !_repeatModes.contains(rawRepeat))) {
      throw BridgeProtocolException(
        'queue.page repeat is not a supported mode',
      );
    }
    _checkPage('queue.page', hasMore, rows.map((row) => row.entry));
    return QueuePageResult(
      revision: revision,
      total: total,
      hasMore: hasMore,
      rows: rows,
      selected: selected,
      active: active,
      shuffle: rawShuffle as bool?,
      repeat: rawRepeat as String?,
    );
  }

  /// Validates a `queue.enqueue` (or `queue.enqueue_many`) reply and every
  /// `enqueued` event arriving with it. The reply and events must carry
  /// [trackId] and the minted occurrence identity on [session]. [op] names
  /// the operation in diagnostics.
  QueueEnqueueResult _checkedQueueEnqueueResult(
    Map<String, Object?> reply,
    List<Map<String, Object?>> events,
    String session,
    String trackId, {
    String op = 'queue.enqueue',
  }) {
    final applied = _expectApplied(reply);
    final change = applied['change'];
    if (change is! Map) {
      throw BridgeProtocolException('$op returned no change object');
    }
    final changeMap = change.cast<String, Object?>();
    if (changeMap['kind'] != 'enqueued') {
      throw BridgeProtocolException(
        '$op returned change kind ${changeMap['kind']}',
      );
    }
    final entry = _parseLoad(changeMap['entry'], '$op.change.entry');
    if (entry.session != session) {
      throw BridgeProtocolException(
        '$op entry session ${entry.session} does not match $session',
      );
    }
    final replyTrackId = changeMap['track_id'];
    final queueLen = changeMap['queue_len'];
    if (replyTrackId is! String || queueLen is! String) {
      throw BridgeProtocolException('$op change fields are not strings');
    }
    if (replyTrackId != trackId) {
      throw BridgeProtocolException(
        '$op track_id $replyTrackId does not match $trackId',
      );
    }
    for (final event in events) {
      final eventMap = (event['change'] as Map).cast<String, Object?>();
      if (eventMap['kind'] != 'enqueued') continue;
      final eventEntry = _parseLoad(eventMap['entry'], 'event.change.entry');
      if (eventEntry != entry) {
        throw BridgeProtocolException(
          'enqueued event entry $eventEntry does not match $entry',
        );
      }
      if (eventMap['track_id'] != trackId) {
        throw BridgeProtocolException(
          'enqueued event track_id ${eventMap['track_id']} does not match $trackId',
        );
      }
      if (eventMap['queue_len'] != queueLen) {
        throw BridgeProtocolException(
          'enqueued event queue_len ${eventMap['queue_len']} does not match $queueLen',
        );
      }
    }
    return QueueEnqueueResult(
      entry: entry,
      trackId: replyTrackId,
      queueLen: queueLen,
    );
  }

  /// Validates a `queue.remove` reply and every `removed` event arriving with
  /// it. A non-null reply change and every `removed` event must carry [entry]
  /// on [session].
  QueueRemoveResult _checkedQueueRemoveResult(
    Map<String, Object?> reply,
    List<Map<String, Object?>> events,
    String session,
    LoadRef entry,
  ) {
    final applied = _expectApplied(reply);
    final change = applied['change'];
    var result = QueueRemoveResult(changed: false);
    if (change != null) {
      if (change is! Map) {
        throw BridgeProtocolException('queue.remove change is not an object');
      }
      final changeMap = change.cast<String, Object?>();
      if (changeMap['kind'] != 'removed') {
        throw BridgeProtocolException(
          'queue.remove returned change kind ${changeMap['kind']}',
        );
      }
      final removedEntry = _parseLoad(
        changeMap['entry'],
        'queue.remove.change.entry',
      );
      if (removedEntry.session != session || removedEntry != entry) {
        throw BridgeProtocolException(
          'queue.remove removed $removedEntry, expected $entry',
        );
      }
      final queueLen = changeMap['queue_len'];
      if (queueLen is! String) {
        throw BridgeProtocolException(
          'queue.remove queue_len is not a string',
        );
      }
      result = QueueRemoveResult(
        changed: true,
        entry: removedEntry,
        queueLen: queueLen,
      );
    }
    for (final event in events) {
      final eventMap = (event['change'] as Map).cast<String, Object?>();
      if (eventMap['kind'] != 'removed') continue;
      final eventEntry = _parseLoad(eventMap['entry'], 'event.change.entry');
      if (eventEntry.session != session || eventEntry != entry) {
        throw BridgeProtocolException(
          'removed event entry $eventEntry does not match $entry',
        );
      }
      if (result.changed && eventMap['queue_len'] != result.queueLen) {
        throw BridgeProtocolException(
          'removed event queue_len ${eventMap['queue_len']} does not match ${result.queueLen}',
        );
      }
    }
    return result;
  }

  /// Validates a `library.saved_page` reply. When [expectedRevision] was
  /// supplied by the caller, the returned revision must match it.
  SavedPageResult _checkedSavedPageResult(
    Map<String, Object?> reply,
    String? expectedRevision,
  ) {
    final applied = _expectApplied(reply);
    if (applied['change'] != null) {
      throw BridgeProtocolException(
        'library.saved_page returned unexpected change ${applied['change']}',
      );
    }
    final value = applied['value'];
    if (value is! Map) {
      throw BridgeProtocolException(
        'library.saved_page reply carries no value',
      );
    }
    final map = value.cast<String, Object?>();
    final revision = map['revision'];
    final total = map['total'];
    final hasMore = map['has_more'];
    final rawRows = map['rows'];
    if (revision is! String ||
        total is! String ||
        hasMore is! bool ||
        rawRows is! List) {
      throw BridgeProtocolException('library.saved_page value has bad fields');
    }
    if (expectedRevision != null && revision != expectedRevision) {
      throw BridgeProtocolException(
        'library.saved_page revision $revision does not match $expectedRevision',
      );
    }
    final rows = <SavedRow>[];
    for (var i = 0; i < rawRows.length; i++) {
      final raw = rawRows[i];
      if (raw is! Map) {
        throw BridgeProtocolException(
          'library.saved_page.rows[$i] is not an object',
        );
      }
      final rowMap = raw.cast<String, Object?>();
      final item = _parseItem(rowMap['item'], 'library.saved_page.rows[$i].item');
      final favorite = rowMap['favorite'];
      if (favorite is! bool) {
        throw BridgeProtocolException(
          'library.saved_page.rows[$i].favorite is not a boolean',
        );
      }
      rows.add(SavedRow(item: item, favorite: favorite));
    }
    return SavedPageResult(
      revision: revision,
      total: total,
      hasMore: hasMore,
      rows: rows,
    );
  }

  QueueMoveResult _checkedQueueMoveResult(
    Map<String, Object?> reply,
    List<Map<String, Object?>> events,
    String session,
    LoadRef entry,
    LoadRef? before,
  ) {
    final applied = _expectApplied(reply);
    final change = applied['change'];
    final QueueMoveResult result;
    if (change == null) {
      result = const QueueMoveResult(changed: false);
    } else {
      if (change is! Map) {
        throw BridgeProtocolException('queue.move change is not an object');
      }
      final changeMap = change.cast<String, Object?>();
      if (changeMap['kind'] != 'queue_moved') {
        throw BridgeProtocolException(
          'queue.move returned change kind ${changeMap['kind']}',
        );
      }
      final movedEntry = _parseLoad(
        changeMap['entry'],
        'queue.move.change.entry',
      );
      if (movedEntry.session != session || movedEntry != entry) {
        throw BridgeProtocolException(
          'queue.move moved $movedEntry, expected $entry',
        );
      }
      final rawBefore = changeMap['before'];
      final LoadRef? movedBefore;
      if (rawBefore == null) {
        movedBefore = null;
      } else {
        movedBefore = _parseLoad(rawBefore, 'queue.move.change.before');
        if (movedBefore.session != session) {
          throw BridgeProtocolException(
            'queue.move before $movedBefore does not match session $session',
          );
        }
      }
      if (movedBefore != before) {
        throw BridgeProtocolException(
          'queue.move before $movedBefore, expected $before',
        );
      }
      result = QueueMoveResult(
        changed: true,
        entry: movedEntry,
        before: movedBefore,
      );
    }
    for (final event in events) {
      final eventMap = (event['change'] as Map).cast<String, Object?>();
      if (eventMap['kind'] != 'queue_moved') continue;
      final eventEntry = _parseLoad(eventMap['entry'], 'event.change.entry');
      if (eventEntry.session != session || eventEntry != entry) {
        throw BridgeProtocolException(
          'queue_moved event entry $eventEntry does not match $entry',
        );
      }
      final rawEventBefore = eventMap['before'];
      final eventBefore = rawEventBefore == null
          ? null
          : _parseLoad(rawEventBefore, 'event.change.before');
      if (eventBefore != null && eventBefore.session != session) {
        throw BridgeProtocolException(
          'queue_moved event before $eventBefore does not match session $session',
        );
      }
      if (eventBefore != before) {
        throw BridgeProtocolException(
          'queue_moved event before $eventBefore does not match $before',
        );
      }
    }
    return result;
  }

  QueueModeResult _checkedQueueModeResult(
    Map<String, Object?> reply,
    List<Map<String, Object?>> events,
    bool? requestedShuffle,
    String? requestedRepeat,
  ) {
    final applied = _expectApplied(reply);
    final change = applied['change'];
    final QueueModeResult result;
    if (change == null) {
      result = QueueModeResult(changed: false);
    } else {
      if (change is! Map) {
        throw BridgeProtocolException('queue.mode change is not an object');
      }
      final changeMap = change.cast<String, Object?>();
      if (changeMap['kind'] != 'queue_mode') {
        throw BridgeProtocolException(
          'queue.mode returned change kind ${changeMap['kind']}',
        );
      }
      final shuffle = changeMap['shuffle'];
      final repeat = changeMap['repeat'];
      if (shuffle is! bool ||
          repeat is! String ||
          !_repeatModes.contains(repeat)) {
        throw BridgeProtocolException('queue.mode change has bad fields');
      }
      if (requestedShuffle != null && shuffle != requestedShuffle) {
        throw BridgeProtocolException(
          'queue.mode shuffle $shuffle does not match $requestedShuffle',
        );
      }
      if (requestedRepeat != null && repeat != requestedRepeat) {
        throw BridgeProtocolException(
          'queue.mode repeat $repeat does not match $requestedRepeat',
        );
      }
      result = QueueModeResult(
        changed: true,
        shuffle: shuffle,
        repeat: repeat,
      );
    }
    for (final event in events) {
      final eventMap = (event['change'] as Map).cast<String, Object?>();
      if (eventMap['kind'] != 'queue_mode') continue;
      final eventShuffle = eventMap['shuffle'];
      final eventRepeat = eventMap['repeat'];
      if (eventShuffle is! bool ||
          eventRepeat is! String ||
          !_repeatModes.contains(eventRepeat)) {
        throw BridgeProtocolException('queue_mode event has bad fields');
      }
      if (result.changed &&
          (eventShuffle != result.shuffle || eventRepeat != result.repeat)) {
        throw BridgeProtocolException(
          'queue_mode event ($eventShuffle, $eventRepeat) does not match reply',
        );
      }
    }
    return result;
  }

  PlaylistListResult _checkedPlaylistListResult(Map<String, Object?> reply) {
    final applied = _expectApplied(reply);
    if (applied['change'] != null) {
      throw BridgeProtocolException(
        'playlist.list returned unexpected change ${applied['change']}',
      );
    }
    final value = applied['value'];
    if (value is! Map) {
      throw BridgeProtocolException('playlist.list reply carries no value');
    }
    final map = value.cast<String, Object?>();
    final rawPlaylists = map['playlists'];
    if (rawPlaylists is! List) {
      throw BridgeProtocolException('playlist.list value has bad playlists');
    }
    final playlists = <PlaylistSummary>[];
    for (var i = 0; i < rawPlaylists.length; i++) {
      final raw = rawPlaylists[i];
      if (raw is! Map) {
        throw BridgeProtocolException(
          'playlist.list.playlists[$i] is not an object',
        );
      }
      final rowMap = raw.cast<String, Object?>();
      final id = rowMap['id'];
      final name = rowMap['name'];
      final revision = rowMap['revision'];
      final count = rowMap['count'];
      if (id is! String ||
          name is! String ||
          revision is! String ||
          count is! String) {
        throw BridgeProtocolException(
          'playlist.list.playlists[$i] has bad fields',
        );
      }
      playlists.add(
        PlaylistSummary(id: id, name: name, revision: revision, count: count),
      );
    }
    return PlaylistListResult(playlists: playlists);
  }

  /// Validates a `playlist.directory_page` reply. The revision, total,
  /// has_more, and rows fields must be well-formed; each row must carry a
  /// canonical id, name, revision, and count.
  PlaylistDirectoryPageResult _checkedPlaylistDirectoryPageResult(
    Map<String, Object?> reply,
  ) {
    final applied = _expectApplied(reply);
    if (applied['change'] != null) {
      throw BridgeProtocolException(
        'playlist.directory_page returned unexpected change '
        '${applied['change']}',
      );
    }
    final value = applied['value'];
    if (value is! Map) {
      throw BridgeProtocolException(
        'playlist.directory_page reply carries no value',
      );
    }
    final map = value.cast<String, Object?>();
    final revision = map['revision'];
    final total = map['total'];
    final hasMore = map['has_more'];
    final rawRows = map['rows'];
    if (revision is! String ||
        total is! String ||
        hasMore is! bool ||
        rawRows is! List) {
      throw BridgeProtocolException(
        'playlist.directory_page value has bad fields',
      );
    }
    final rows = <PlaylistSummary>[];
    for (var i = 0; i < rawRows.length; i++) {
      final raw = rawRows[i];
      if (raw is! Map) {
        throw BridgeProtocolException(
          'playlist.directory_page.rows[$i] is not an object',
        );
      }
      final rowMap = raw.cast<String, Object?>();
      final id = rowMap['id'];
      final name = rowMap['name'];
      final rowRevision = rowMap['revision'];
      final count = rowMap['count'];
      if (id is! String ||
          name is! String ||
          rowRevision is! String ||
          count is! String) {
        throw BridgeProtocolException(
          'playlist.directory_page.rows[$i] has bad fields',
        );
      }
      rows.add(
        PlaylistSummary(
          id: id,
          name: name,
          revision: rowRevision,
          count: count,
        ),
      );
    }
    _checkPage('playlist.directory_page', hasMore, rows.map((row) => row.id));
    return PlaylistDirectoryPageResult(
      revision: revision,
      total: total,
      hasMore: hasMore,
      rows: rows,
    );
  }

  PlaylistPageResult _checkedPlaylistPageResult(
    Map<String, Object?> reply,
    String session,
  ) {
    final applied = _expectApplied(reply);
    if (applied['change'] != null) {
      throw BridgeProtocolException(
        'playlist.page returned unexpected change ${applied['change']}',
      );
    }
    final value = applied['value'];
    if (value is! Map) {
      throw BridgeProtocolException('playlist.page reply carries no value');
    }
    final map = value.cast<String, Object?>();
    if (map.containsKey('revision')) {
      throw BridgeProtocolException(
        'playlist.page value carried unexpected revision field',
      );
    }
    final rawRows = map['rows'];
    final total = map['total'];
    final hasMore = map['has_more'];
    if (rawRows is! List || total is! String || hasMore is! bool) {
      throw BridgeProtocolException('playlist.page value has bad fields');
    }
    final rows = <QueueRow>[];
    for (var i = 0; i < rawRows.length; i++) {
      final raw = rawRows[i];
      if (raw is! Map) {
        throw BridgeProtocolException(
          'playlist.page.rows[$i] is not an object',
        );
      }
      final rowMap = raw.cast<String, Object?>();
      final entry = _parseLoad(rowMap['entry'], 'playlist.page.rows[$i].entry');
      if (entry.session != session) {
        throw BridgeProtocolException(
          'playlist.page row entry $entry does not match session $session',
        );
      }
      final trackId = rowMap['track_id'];
      if (trackId is! String) {
        throw BridgeProtocolException(
          'playlist.page.rows[$i].track_id is not a string',
        );
      }
      rows.add(QueueRow(entry: entry, trackId: trackId));
    }
    return PlaylistPageResult(rows: rows, total: total, hasMore: hasMore);
  }

  PlaylistCreateResult _checkedPlaylistCreateResult(
    Map<String, Object?> reply,
    List<Map<String, Object?>> events,
  ) {
    final applied = _expectApplied(reply);
    final change = applied['change'];
    if (change is! Map) {
      throw BridgeProtocolException('playlist.create change is not an object');
    }
    final changeMap = change.cast<String, Object?>();
    if (changeMap['kind'] != 'playlist_created') {
      throw BridgeProtocolException(
        'playlist.create returned change kind ${changeMap['kind']}',
      );
    }
    final playlist = changeMap['playlist'];
    final name = changeMap['name'];
    final revision = changeMap['revision'];
    if (playlist is! String || name is! String || revision is! String) {
      throw BridgeProtocolException('playlist.create change has bad fields');
    }
    for (final event in events) {
      final eventMap = (event['change'] as Map).cast<String, Object?>();
      if (eventMap['kind'] != 'playlist_created') continue;
      if (eventMap['playlist'] != playlist ||
          eventMap['name'] != name ||
          eventMap['revision'] != revision) {
        throw BridgeProtocolException(
          'playlist_created event does not match reply',
        );
      }
    }
    return PlaylistCreateResult(
      playlist: playlist,
      name: name,
      revision: revision,
    );
  }

  PlaylistRenameResult _checkedPlaylistRenameResult(
    Map<String, Object?> reply,
    List<Map<String, Object?>> events,
    String expectedPlaylist,
  ) {
    final applied = _expectApplied(reply);
    final change = applied['change'];
    final PlaylistRenameResult result;
    if (change == null) {
      result = PlaylistRenameResult(changed: false);
    } else {
      if (change is! Map) {
        throw BridgeProtocolException('playlist.rename change is not an object');
      }
      final changeMap = change.cast<String, Object?>();
      if (changeMap['kind'] != 'playlist_renamed') {
        throw BridgeProtocolException(
          'playlist.rename returned change kind ${changeMap['kind']}',
        );
      }
      final playlist = changeMap['playlist'];
      final name = changeMap['name'];
      final revision = changeMap['revision'];
      if (playlist is! String || name is! String || revision is! String) {
        throw BridgeProtocolException('playlist.rename change has bad fields');
      }
      if (playlist != expectedPlaylist) {
        throw BridgeProtocolException(
          'playlist.rename playlist $playlist does not match $expectedPlaylist',
        );
      }
      result = PlaylistRenameResult(
        changed: true,
        playlist: playlist,
        name: name,
        revision: revision,
      );
    }
    for (final event in events) {
      final eventMap = (event['change'] as Map).cast<String, Object?>();
      if (eventMap['kind'] != 'playlist_renamed') continue;
      if (eventMap['playlist'] != expectedPlaylist) {
        throw BridgeProtocolException(
          'playlist_renamed event playlist ${eventMap['playlist']} does not match $expectedPlaylist',
        );
      }
      if (result.changed &&
          (eventMap['name'] != result.name ||
              eventMap['revision'] != result.revision)) {
        throw BridgeProtocolException(
          'playlist_renamed event does not match reply',
        );
      }
    }
    return result;
  }

  PlaylistAddResult _checkedPlaylistAddResult(
    Map<String, Object?> reply,
    List<Map<String, Object?>> events,
    String session,
    String expectedPlaylist,
    String expectedTrackId,
  ) {
    final applied = _expectApplied(reply);
    final change = applied['change'];
    if (change is! Map) {
      throw BridgeProtocolException('playlist.add change is not an object');
    }
    final changeMap = change.cast<String, Object?>();
    if (changeMap['kind'] != 'playlist_added') {
      throw BridgeProtocolException(
        'playlist.add returned change kind ${changeMap['kind']}',
      );
    }
    final playlist = changeMap['playlist'];
    final entry = _parseLoad(changeMap['entry'], 'playlist.add.change.entry');
    final trackId = changeMap['track_id'];
    final revision = changeMap['revision'];
    if (playlist is! String || trackId is! String || revision is! String) {
      throw BridgeProtocolException('playlist.add change has bad fields');
    }
    if (playlist != expectedPlaylist) {
      throw BridgeProtocolException(
        'playlist.add playlist $playlist does not match $expectedPlaylist',
      );
    }
    if (entry.session != session) {
      throw BridgeProtocolException(
        'playlist.add entry $entry does not match session $session',
      );
    }
    if (trackId != expectedTrackId) {
      throw BridgeProtocolException(
        'playlist.add track_id $trackId does not match $expectedTrackId',
      );
    }
    for (final event in events) {
      final eventMap = (event['change'] as Map).cast<String, Object?>();
      if (eventMap['kind'] != 'playlist_added') continue;
      final eventEntry = _parseLoad(eventMap['entry'], 'event.change.entry');
      if (eventMap['playlist'] != playlist ||
          eventEntry != entry ||
          eventMap['track_id'] != trackId ||
          eventMap['revision'] != revision) {
        throw BridgeProtocolException(
          'playlist_added event does not match reply',
        );
      }
    }
    return PlaylistAddResult(
      playlist: playlist,
      entry: entry,
      trackId: trackId,
      revision: revision,
    );
  }

  PlaylistRemoveResult _checkedPlaylistRemoveResult(
    Map<String, Object?> reply,
    List<Map<String, Object?>> events,
    String session,
    String expectedPlaylist,
    LoadRef expectedEntry,
  ) {
    final applied = _expectApplied(reply);
    final change = applied['change'];
    if (change is! Map) {
      throw BridgeProtocolException('playlist.remove change is not an object');
    }
    final changeMap = change.cast<String, Object?>();
    if (changeMap['kind'] != 'playlist_removed') {
      throw BridgeProtocolException(
        'playlist.remove returned change kind ${changeMap['kind']}',
      );
    }
    final playlist = changeMap['playlist'];
    final entry = _parseLoad(
      changeMap['entry'],
      'playlist.remove.change.entry',
    );
    final revision = changeMap['revision'];
    if (playlist is! String || revision is! String) {
      throw BridgeProtocolException('playlist.remove change has bad fields');
    }
    if (playlist != expectedPlaylist) {
      throw BridgeProtocolException(
        'playlist.remove playlist $playlist does not match $expectedPlaylist',
      );
    }
    if (entry.session != session || entry != expectedEntry) {
      throw BridgeProtocolException(
        'playlist.remove entry $entry does not match $expectedEntry',
      );
    }
    for (final event in events) {
      final eventMap = (event['change'] as Map).cast<String, Object?>();
      if (eventMap['kind'] != 'playlist_removed') continue;
      final eventEntry = _parseLoad(eventMap['entry'], 'event.change.entry');
      if (eventMap['playlist'] != playlist ||
          eventEntry != entry ||
          eventMap['revision'] != revision) {
        throw BridgeProtocolException(
          'playlist_removed event does not match reply',
        );
      }
    }
    return PlaylistRemoveResult(
      playlist: playlist,
      entry: entry,
      revision: revision,
    );
  }

  PlaylistMoveResult _checkedPlaylistMoveResult(
    Map<String, Object?> reply,
    List<Map<String, Object?>> events,
    String session,
    String expectedPlaylist,
    LoadRef expectedEntry,
    LoadRef? expectedBefore,
  ) {
    final applied = _expectApplied(reply);
    final change = applied['change'];
    final PlaylistMoveResult result;
    if (change == null) {
      result = PlaylistMoveResult(changed: false);
    } else {
      if (change is! Map) {
        throw BridgeProtocolException('playlist.move change is not an object');
      }
      final changeMap = change.cast<String, Object?>();
      if (changeMap['kind'] != 'playlist_moved') {
        throw BridgeProtocolException(
          'playlist.move returned change kind ${changeMap['kind']}',
        );
      }
      final playlist = changeMap['playlist'];
      final entry = _parseLoad(
        changeMap['entry'],
        'playlist.move.change.entry',
      );
      final rawBefore = changeMap['before'];
      final LoadRef? before;
      if (rawBefore == null) {
        before = null;
      } else {
        before = _parseLoad(rawBefore, 'playlist.move.change.before');
        if (before.session != session) {
          throw BridgeProtocolException(
            'playlist.move before $before does not match session $session',
          );
        }
      }
      final revision = changeMap['revision'];
      if (playlist is! String || revision is! String) {
        throw BridgeProtocolException('playlist.move change has bad fields');
      }
      if (playlist != expectedPlaylist) {
        throw BridgeProtocolException(
          'playlist.move playlist $playlist does not match $expectedPlaylist',
        );
      }
      if (entry.session != session || entry != expectedEntry) {
        throw BridgeProtocolException(
          'playlist.move entry $entry does not match $expectedEntry',
        );
      }
      if (before != expectedBefore) {
        throw BridgeProtocolException(
          'playlist.move before $before does not match $expectedBefore',
        );
      }
      result = PlaylistMoveResult(
        changed: true,
        playlist: playlist,
        entry: entry,
        before: before,
        revision: revision,
      );
    }
    for (final event in events) {
      final eventMap = (event['change'] as Map).cast<String, Object?>();
      if (eventMap['kind'] != 'playlist_moved') continue;
      final eventEntry = _parseLoad(eventMap['entry'], 'event.change.entry');
      final rawEventBefore = eventMap['before'];
      final eventBefore = rawEventBefore == null
          ? null
          : _parseLoad(rawEventBefore, 'event.change.before');
      if (eventMap['playlist'] != expectedPlaylist ||
          eventEntry != expectedEntry ||
          eventBefore != expectedBefore) {
        throw BridgeProtocolException(
          'playlist_moved event does not match command',
        );
      }
      if (result.changed && eventMap['revision'] != result.revision) {
        throw BridgeProtocolException(
          'playlist_moved event revision does not match reply',
        );
      }
    }
    return result;
  }

  BookmarkListResult _checkedBookmarkListResult(
    Map<String, Object?> reply,
    String? expectedEdition,
  ) {
    final applied = _expectApplied(reply);
    if (applied['change'] != null) {
      throw BridgeProtocolException(
        'bookmark.list returned unexpected change ${applied['change']}',
      );
    }
    final value = applied['value'];
    if (value is! Map) {
      throw BridgeProtocolException('bookmark.list reply carries no value');
    }
    final map = value.cast<String, Object?>();
    final rawBookmarks = map['bookmarks'];
    if (rawBookmarks is! List) {
      throw BridgeProtocolException('bookmark.list value has bad bookmarks');
    }
    final bookmarks = <BookmarkRow>[];
    for (var i = 0; i < rawBookmarks.length; i++) {
      final row = _parseBookmarkRow(
        rawBookmarks[i],
        'bookmark.list.bookmarks[$i]',
        expectedEdition,
      );
      bookmarks.add(row);
    }
    return BookmarkListResult(bookmarks: bookmarks);
  }

  /// Parses and validates one bookmark row, shared by `bookmark.list` and
  /// `bookmark.page` so both produce identical row shapes. When
  /// [expectedEdition] is supplied the row edition must match it.
  BookmarkRow _parseBookmarkRow(
    Object? raw,
    String path,
    String? expectedEdition,
  ) {
    if (raw is! Map) {
      throw BridgeProtocolException('$path is not an object');
    }
    final rowMap = raw.cast<String, Object?>();
    final id = rowMap['id'];
    final name = rowMap['name'];
    final edition = rowMap['edition'];
    final kind = rowMap['kind'];
    if (id is! String ||
        name is! String ||
        edition is! String ||
        kind is! String) {
      throw BridgeProtocolException('$path has bad fields');
    }
    if (expectedEdition != null && edition != expectedEdition) {
      throw BridgeProtocolException(
        '$path row edition $edition does not match filter $expectedEdition',
      );
    }
    if (kind == 'passage') {
      final section = rowMap['section'];
      final offset = rowMap['offset'];
      if (section is! String ||
          offset is! String ||
          rowMap['page'] != null ||
          rowMap['layout'] != null) {
        throw BridgeProtocolException('$path has bad passage fields');
      }
      return BookmarkRow(
        id: id,
        name: name,
        edition: edition,
        kind: kind,
        section: section,
        offset: offset,
      );
    }
    if (kind == 'page') {
      final page = rowMap['page'];
      final layout = rowMap['layout'];
      if (page is! String ||
          rowMap['section'] != null ||
          rowMap['offset'] != null ||
          (layout != null && layout is! String)) {
        throw BridgeProtocolException('$path has bad page fields');
      }
      return BookmarkRow(
        id: id,
        name: name,
        edition: edition,
        kind: kind,
        page: page,
        layout: layout as String?,
      );
    }
    throw BridgeProtocolException('$path has unknown kind $kind');
  }

  /// Validates a `bookmark.page` reply. The revision, total, has_more, and
  /// rows fields must be well-formed; each row must match the optional
  /// [expectedEdition] filter.
  BookmarkPageResult _checkedBookmarkPageResult(
    Map<String, Object?> reply,
    String? expectedEdition,
  ) {
    final applied = _expectApplied(reply);
    if (applied['change'] != null) {
      throw BridgeProtocolException(
        'bookmark.page returned unexpected change ${applied['change']}',
      );
    }
    final value = applied['value'];
    if (value is! Map) {
      throw BridgeProtocolException('bookmark.page reply carries no value');
    }
    final map = value.cast<String, Object?>();
    final revision = map['revision'];
    final total = map['total'];
    final hasMore = map['has_more'];
    final rawRows = map['rows'];
    if (revision is! String ||
        total is! String ||
        hasMore is! bool ||
        rawRows is! List) {
      throw BridgeProtocolException('bookmark.page value has bad fields');
    }
    final rows = <BookmarkRow>[];
    for (var i = 0; i < rawRows.length; i++) {
      rows.add(
        _parseBookmarkRow(rawRows[i], 'bookmark.page.rows[$i]', expectedEdition),
      );
    }
    _checkPage('bookmark.page', hasMore, rows.map((row) => row.id));
    return BookmarkPageResult(
      revision: revision,
      total: total,
      hasMore: hasMore,
      rows: rows,
    );
  }

  BookmarkAddResult _checkedBookmarkAddResult(
    Map<String, Object?> reply,
    List<Map<String, Object?>> events,
    String expectedId,
    String expectedEdition,
  ) {
    final applied = _expectApplied(reply);
    final change = applied['change'];
    if (change is! Map) {
      throw BridgeProtocolException('bookmark.add change is not an object');
    }
    final changeMap = change.cast<String, Object?>();
    if (changeMap['kind'] != 'bookmark_added') {
      throw BridgeProtocolException(
        'bookmark.add returned change kind ${changeMap['kind']}',
      );
    }
    final id = changeMap['id'];
    final name = changeMap['name'];
    final edition = changeMap['edition'];
    if (id is! String || name is! String || edition is! String) {
      throw BridgeProtocolException('bookmark.add change has bad fields');
    }
    if (id != expectedId) {
      throw BridgeProtocolException(
        'bookmark.add id $id does not match $expectedId',
      );
    }
    if (edition != expectedEdition) {
      throw BridgeProtocolException(
        'bookmark.add edition $edition does not match $expectedEdition',
      );
    }
    for (final event in events) {
      final eventMap = (event['change'] as Map).cast<String, Object?>();
      if (eventMap['kind'] != 'bookmark_added') continue;
      if (eventMap['id'] != id ||
          eventMap['name'] != name ||
          eventMap['edition'] != edition) {
        throw BridgeProtocolException(
          'bookmark_added event does not match reply',
        );
      }
    }
    return BookmarkAddResult(id: id, name: name, edition: edition);
  }

  BookmarkRemoveResult _checkedBookmarkRemoveResult(
    Map<String, Object?> reply,
    List<Map<String, Object?>> events,
    String expectedId,
  ) {
    final applied = _expectApplied(reply);
    final change = applied['change'];
    final BookmarkRemoveResult result;
    if (change == null) {
      result = BookmarkRemoveResult(changed: false);
    } else {
      if (change is! Map) {
        throw BridgeProtocolException('bookmark.remove change is not an object');
      }
      final changeMap = change.cast<String, Object?>();
      if (changeMap['kind'] != 'bookmark_removed') {
        throw BridgeProtocolException(
          'bookmark.remove returned change kind ${changeMap['kind']}',
        );
      }
      final id = changeMap['id'];
      if (id is! String || id != expectedId) {
        throw BridgeProtocolException(
          'bookmark.remove id $id does not match $expectedId',
        );
      }
      result = BookmarkRemoveResult(changed: true, id: id);
    }
    for (final event in events) {
      final eventMap = (event['change'] as Map).cast<String, Object?>();
      if (eventMap['kind'] != 'bookmark_removed') continue;
      if (eventMap['id'] != expectedId) {
        throw BridgeProtocolException(
          'bookmark_removed event id ${eventMap['id']} does not match $expectedId',
        );
      }
    }
    return result;
  }

  SettingsSnapshot _checkedSettingsGetResult(Map<String, Object?> reply) {
    final applied = _expectApplied(reply);
    if (applied['change'] != null) {
      throw BridgeProtocolException(
        'settings.get returned unexpected change ${applied['change']}',
      );
    }
    final value = applied['value'];
    if (value is! Map) {
      throw BridgeProtocolException('settings.get reply carries no value');
    }
    return _parseSettingsSnapshot(
      value.cast<String, Object?>(),
      'settings.get.value',
    );
  }

  SettingsSetResult _checkedSettingsSetResult(
    Map<String, Object?> reply,
    List<Map<String, Object?>> events, {
    String? language,
    String? theme,
    String? region,
    String? providerId,
    bool? disabled,
  }) {
    final applied = _expectApplied(reply);
    final change = applied['change'];
    final SettingsSetResult result;
    if (change == null) {
      result = const SettingsSetResult(changed: false);
    } else {
      if (change is! Map) {
        throw BridgeProtocolException('settings.set change is not an object');
      }
      final changeMap = change.cast<String, Object?>();
      if (changeMap['kind'] != 'settings') {
        throw BridgeProtocolException(
          'settings.set returned change kind ${changeMap['kind']}',
        );
      }
      final snapshot = _parseSettingsSnapshot(changeMap, 'settings.set.change');
      if (language != null && snapshot.language != language) {
        throw BridgeProtocolException(
          'settings.set language ${snapshot.language} does not match $language',
        );
      }
      if (theme != null && snapshot.theme != theme) {
        throw BridgeProtocolException(
          'settings.set theme ${snapshot.theme} does not match $theme',
        );
      }
      if (region != null && snapshot.region != region) {
        throw BridgeProtocolException(
          'settings.set region ${snapshot.region} does not match $region',
        );
      }
      if (providerId != null && disabled != null) {
        final isDisabled = snapshot.disabledProviders.contains(providerId);
        if (isDisabled != disabled) {
          throw BridgeProtocolException(
            'settings.set provider $providerId disabled=$isDisabled does not match $disabled',
          );
        }
      }
      result = SettingsSetResult(changed: true, settings: snapshot);
    }
    for (final event in events) {
      final eventMap = (event['change'] as Map).cast<String, Object?>();
      if (eventMap['kind'] != 'settings') continue;
      final eventSnapshot = _parseSettingsSnapshot(eventMap, 'event.change');
      if (result.changed && eventSnapshot != result.settings) {
        throw BridgeProtocolException(
          'settings event $eventSnapshot does not match reply ${result.settings}',
        );
      }
    }
    return result;
  }

  SettingsSnapshot _parseSettingsSnapshot(
    Map<String, Object?> map,
    String path,
  ) {
    final language = map['language'];
    final theme = map['theme'];
    final region = map['region'];
    final rawDisabled = map['disabled_providers'];
    if (language is! String ||
        theme is! String ||
        !_themes.contains(theme) ||
        region is! String ||
        rawDisabled is! List) {
      throw BridgeProtocolException('$path has bad fields');
    }
    final disabled = <String>[];
    for (var i = 0; i < rawDisabled.length; i++) {
      final item = rawDisabled[i];
      if (item is! String) {
        throw BridgeProtocolException(
          '$path.disabled_providers[$i] is not a string',
        );
      }
      disabled.add(item);
    }
    return SettingsSnapshot(
      language: language,
      theme: theme,
      region: region,
      disabledProviders: disabled,
    );
  }

  /// Throw when [applied] carries a non-null change: every download.* result
  /// carries `change: null`; transitions ride on the event envelopes instead.
  static void _expectNullChange(Map<String, Object?> applied, String op) {
    if (applied['change'] != null) {
      throw BridgeProtocolException(
        '$op returned unexpected change ${applied['change']}',
      );
    }
  }

  /// Throw when [map] carries a key outside [allowed] or misses a [required]
  /// key. The wire decoder validates each download shape family, so the
  /// per-op key set is enforced here to reject a well-formed shape of the
  /// wrong op.
  static void _expectValueKeys(
    Map<String, Object?> map,
    Set<String> allowed,
    Set<String> required,
    String path,
  ) {
    for (final key in map.keys) {
      if (!allowed.contains(key)) {
        throw BridgeProtocolException('$path has unexpected field "$key"');
      }
    }
    for (final key in required) {
      if (!map.containsKey(key)) {
        throw BridgeProtocolException('$path is missing "$key"');
      }
    }
  }

  static String _expectDownloadPhase(Object? value, String path) {
    if (value is! String || !DownloadPhase.values.contains(value)) {
      throw BridgeProtocolException('$path has an unsupported download phase');
    }
    return value;
  }

  static String? _expectDownloadError(Object? value, String path) {
    if (value == null) return null;
    if (value is! String || !DownloadErrors.values.contains(value)) {
      throw BridgeProtocolException('$path has an unsupported download error');
    }
    return value;
  }

  static void _expectNoEvents(List<Map<String, Object?>> events, String op) {
    if (events.isNotEmpty) {
      throw BridgeProtocolException(
        '$op returned ${events.length} unexpected events',
      );
    }
  }

  DownloadAttemptRef _parseDownloadAttempt(Object? value, String path) {
    if (value is! Map) {
      throw BridgeProtocolException('$path is not an object');
    }
    final map = value.cast<String, Object?>();
    final job = map['job'];
    final serial = map['serial'];
    if (job is! String || serial is! String) {
      throw BridgeProtocolException('$path fields are not strings');
    }
    return DownloadAttemptRef(job, serial);
  }

  /// Validates the download events arriving with a download.* reply. Every
  /// event must be a `download` change for [job] carrying one of the
  /// [transitions] this op emits; when [item] is supplied the event item must
  /// match it. Anything else fails the request before any event is emitted.
  void _checkDownloadEvents(
    List<Map<String, Object?>> events,
    String job,
    String op,
    Set<String> transitions, {
    ItemRef? item,
  }) {
    for (final event in events) {
      final change = (event['change'] as Map).cast<String, Object?>();
      final kind = change['kind'];
      if (kind != 'download') {
        throw BridgeProtocolException(
          '$op returned unexpected event kind $kind',
        );
      }
      if (change['job'] != job) {
        throw BridgeProtocolException(
          'download event job ${change['job']} does not match $job',
        );
      }
      final phase = change['phase'];
      if (phase is! String || !transitions.contains(phase)) {
        throw BridgeProtocolException(
          '$op returned unexpected download transition $phase',
        );
      }
      if (item != null) {
        final eventItem = _parseItem(change['item'], '$op event item');
        if (eventItem.kind != item.kind || eventItem.id != item.id) {
          throw BridgeProtocolException(
            'download event item $eventItem does not match $item',
          );
        }
      }
    }
  }

  /// Validates a `download.start`/`download.retry` reply and any download
  /// event arriving with it. The value must carry exactly the requested
  /// identities, a well-formed attempt on the same job and a known phase; an
  /// arriving event must carry the `started` transition for the same job (and
  /// the requested item for start).
  DownloadStartResult _checkedDownloadStartResult(
    Map<String, Object?> reply,
    List<Map<String, Object?>> events,
    String job,
    String sourceId, {
    ItemRef? item,
    String op = 'download.start',
  }) {
    final applied = _expectApplied(reply);
    _expectNullChange(applied, op);
    final value = applied['value'];
    if (value is! Map) {
      throw BridgeProtocolException('$op reply carries no value');
    }
    final map = value.cast<String, Object?>();
    _expectValueKeys(
      map,
      _downloadStartValueKeys,
      _downloadStartValueKeys,
      '$op value',
    );
    final replyJob = map['job'];
    final replySourceId = map['source_id'];
    if (replyJob is! String || replySourceId is! String) {
      throw BridgeProtocolException('$op value has bad fields');
    }
    if (replyJob != job || replySourceId != sourceId) {
      throw BridgeProtocolException(
        '$op identities $replyJob/$replySourceId do not match $job/$sourceId',
      );
    }
    final phase = _expectDownloadPhase(map['phase'], '$op value.phase');
    final attempt = _parseDownloadAttempt(map['attempt'], '$op value.attempt');
    if (attempt.job != job) {
      throw BridgeProtocolException(
        '$op attempt job ${attempt.job} does not match $job',
      );
    }
    _checkDownloadEvents(
      events,
      job,
      op,
      _downloadStartedTransition,
      item: item,
    );
    return DownloadStartResult(
      job: replyJob,
      sourceId: replySourceId,
      attempt: attempt,
      phase: phase,
    );
  }

  /// Validates a `download.list` reply. The value must carry exactly
  /// `{revision, total, has_more, rows}` with well-formed track-only rows;
  /// when [expectedRevision] was supplied the returned revision must match
  /// it. download.list never emits events.
  DownloadListResult _checkedDownloadListResult(
    Map<String, Object?> reply,
    List<Map<String, Object?>> events,
    String? expectedRevision,
  ) {
    const op = 'download.list';
    final applied = _expectApplied(reply);
    _expectNullChange(applied, op);
    _expectNoEvents(events, op);
    final value = applied['value'];
    if (value is! Map) {
      throw BridgeProtocolException('$op reply carries no value');
    }
    final map = value.cast<String, Object?>();
    _expectValueKeys(
      map,
      _downloadListValueKeys,
      _downloadListValueKeys,
      '$op value',
    );
    final revision = map['revision'];
    final total = map['total'];
    final hasMore = map['has_more'];
    final rawRows = map['rows'];
    if (revision is! String ||
        total is! String ||
        hasMore is! bool ||
        rawRows is! List) {
      throw BridgeProtocolException('$op value has bad fields');
    }
    if (expectedRevision != null && revision != expectedRevision) {
      throw BridgeProtocolException(
        '$op revision $revision does not match $expectedRevision',
      );
    }
    final rows = <DownloadJobRow>[];
    for (var i = 0; i < rawRows.length; i++) {
      final raw = rawRows[i];
      if (raw is! Map) {
        throw BridgeProtocolException('$op.rows[$i] is not an object');
      }
      final rowMap = raw.cast<String, Object?>();
      final rowPath = '$op.rows[$i]';
      _expectValueKeys(rowMap, _downloadRowKeys, _downloadRowRequired, rowPath);
      final rowJob = rowMap['job'];
      final sourceId = rowMap['source_id'];
      final bytes = rowMap['bytes'];
      if (rowJob is! String || sourceId is! String || bytes is! String) {
        throw BridgeProtocolException('$rowPath has bad fields');
      }
      final phase = _expectDownloadPhase(rowMap['phase'], '$rowPath.phase');
      final item = _parseItem(rowMap['item'], '$rowPath.item');
      if (item.kind != 'track') {
        throw BridgeProtocolException('$rowPath item $item is not a track');
      }
      DownloadAttemptRef? attempt;
      if (rowMap.containsKey('attempt')) {
        attempt = _parseDownloadAttempt(rowMap['attempt'], '$rowPath.attempt');
      }
      final error = _expectDownloadError(rowMap['error'], '$rowPath.error');
      rows.add(
        DownloadJobRow(
          job: rowJob,
          sourceId: sourceId,
          item: item,
          phase: phase,
          bytes: bytes,
          attempt: attempt,
          error: error,
        ),
      );
    }
    return DownloadListResult(
      revision: revision,
      total: total,
      hasMore: hasMore,
      rows: rows,
    );
  }

  /// Validates a `download.pause`/`download.resume` reply. The value must
  /// carry exactly `{job, phase, attempt}` for the requested job, with the
  /// attempt on the same job; these ops never emit events.
  DownloadJobState _checkedDownloadPauseResult(
    Map<String, Object?> reply,
    List<Map<String, Object?>> events,
    String job,
    String op,
  ) {
    final applied = _expectApplied(reply);
    _expectNullChange(applied, op);
    _expectNoEvents(events, op);
    final value = applied['value'];
    if (value is! Map) {
      throw BridgeProtocolException('$op reply carries no value');
    }
    final map = value.cast<String, Object?>();
    _expectValueKeys(
      map,
      _downloadPauseValueKeys,
      _downloadPauseValueKeys,
      '$op value',
    );
    final replyJob = map['job'];
    if (replyJob is! String || replyJob != job) {
      throw BridgeProtocolException('$op job $replyJob does not match $job');
    }
    final phase = _expectDownloadPhase(map['phase'], '$op value.phase');
    final attempt = _parseDownloadAttempt(map['attempt'], '$op value.attempt');
    if (attempt.job != job) {
      throw BridgeProtocolException(
        '$op attempt job ${attempt.job} does not match $job',
      );
    }
    return DownloadJobState(
      changed: true,
      job: replyJob,
      phase: phase,
      attempt: attempt,
    );
  }

  /// Validates a `download.cancel`/`download.remove` reply. A value carries
  /// exactly `{job, phase}` for the requested job; a bare noop reply (no
  /// value) answers an unknown or retired job. An arriving event must carry
  /// one of the [transitions] this op emits for the same job.
  DownloadJobState _checkedDownloadJobPhaseResult(
    Map<String, Object?> reply,
    List<Map<String, Object?>> events,
    String job,
    String op,
    Set<String> transitions,
  ) {
    final applied = _expectApplied(reply);
    _expectNullChange(applied, op);
    _checkDownloadEvents(events, job, op, transitions);
    final value = applied['value'];
    if (value == null) {
      return const DownloadJobState(changed: false);
    }
    if (value is! Map) {
      throw BridgeProtocolException('$op reply value is not an object');
    }
    final map = value.cast<String, Object?>();
    _expectValueKeys(
      map,
      _downloadJobPhaseValueKeys,
      _downloadJobPhaseValueKeys,
      '$op value',
    );
    final replyJob = map['job'];
    if (replyJob is! String || replyJob != job) {
      throw BridgeProtocolException('$op job $replyJob does not match $job');
    }
    final phase = _expectDownloadPhase(map['phase'], '$op value.phase');
    return DownloadJobState(changed: true, job: replyJob, phase: phase);
  }

  /// Validates a `download.event` pump reply. A value carries exactly
  /// `{job, phase, bytes}` plus an optional `error` for the requested job; a
  /// bare noop reply (no value) answers a stale, foreign, duplicate or
  /// out-of-phase pump event. An arriving event must carry a `published` or
  /// `failed` transition for the same job.
  DownloadEventResult _checkedDownloadPumpResult(
    Map<String, Object?> reply,
    List<Map<String, Object?>> events,
    String job,
  ) {
    const op = 'download.event';
    final applied = _expectApplied(reply);
    _expectNullChange(applied, op);
    _checkDownloadEvents(events, job, op, _downloadPumpTransitions);
    final value = applied['value'];
    if (value == null) {
      return const DownloadEventResult(changed: false);
    }
    if (value is! Map) {
      throw BridgeProtocolException('$op reply value is not an object');
    }
    final map = value.cast<String, Object?>();
    _expectValueKeys(
      map,
      _downloadPumpValueKeys,
      _downloadPumpValueRequired,
      '$op value',
    );
    final replyJob = map['job'];
    final bytes = map['bytes'];
    if (replyJob is! String || replyJob != job || bytes is! String) {
      throw BridgeProtocolException('$op value has bad fields');
    }
    final phase = _expectDownloadPhase(map['phase'], '$op value.phase');
    final error = _expectDownloadError(map['error'], '$op value.error');
    return DownloadEventResult(
      changed: true,
      job: replyJob,
      phase: phase,
      bytes: bytes,
      error: error,
    );
  }

  /// Validates a `download.restore` reply. The value must carry exactly
  /// `{job, source_id, phase}` for the requested identities with the phase
  /// always `published`; an arriving event must carry the `published`
  /// transition for the same job and item.
  DownloadRestoreResult _checkedDownloadRestoreResult(
    Map<String, Object?> reply,
    List<Map<String, Object?>> events,
    String job,
    String sourceId,
    ItemRef item,
  ) {
    const op = 'download.restore';
    final applied = _expectApplied(reply);
    _expectNullChange(applied, op);
    final value = applied['value'];
    if (value is! Map) {
      throw BridgeProtocolException('$op reply carries no value');
    }
    final map = value.cast<String, Object?>();
    _expectValueKeys(
      map,
      _downloadRestoreValueKeys,
      _downloadRestoreValueKeys,
      '$op value',
    );
    final replyJob = map['job'];
    final replySourceId = map['source_id'];
    if (replyJob is! String || replySourceId is! String) {
      throw BridgeProtocolException('$op value has bad fields');
    }
    if (replyJob != job || replySourceId != sourceId) {
      throw BridgeProtocolException(
        '$op identities $replyJob/$replySourceId do not match $job/$sourceId',
      );
    }
    final phase = map['phase'];
    if (phase != DownloadPhase.published) {
      throw BridgeProtocolException('$op phase $phase is not published');
    }
    _checkDownloadEvents(
      events,
      job,
      op,
      _downloadPublishedTransition,
      item: item,
    );
    return DownloadRestoreResult(
      job: replyJob,
      sourceId: replySourceId,
      phase: DownloadPhase.published,
    );
  }

  /// Validates a `local_file.begin` reply. The value must carry exactly
  /// `{file_id, verification:{session, serial}}` for the requested file with
  /// a well-formed ticket; local_file.* ops never emit events.
  LocalFileBeginResult _checkedLocalFileBeginResult(
    Map<String, Object?> reply,
    List<Map<String, Object?>> events,
    String fileId,
  ) {
    const op = 'local_file.begin';
    final applied = _expectApplied(reply);
    _expectNullChange(applied, op);
    _expectNoEvents(events, op);
    final value = applied['value'];
    if (value is! Map) {
      throw BridgeProtocolException('$op reply carries no value');
    }
    final map = value.cast<String, Object?>();
    _expectValueKeys(
      map,
      _localFileBeginValueKeys,
      _localFileBeginValueKeys,
      '$op value',
    );
    final replyFileId = map['file_id'];
    if (replyFileId is! String || replyFileId != fileId) {
      throw BridgeProtocolException(
        '$op file_id $replyFileId does not match $fileId',
      );
    }
    final verification = _parseLocalFileVerification(
      map['verification'],
      '$op value.verification',
    );
    return LocalFileBeginResult(
      fileId: replyFileId,
      verification: verification,
    );
  }

  /// Validates a `local_file.verified`/`local_file.restore` reply. The value
  /// must carry exactly `{file_id, linked}` for the requested file with
  /// linked the literal boolean true; these ops never emit events.
  LocalFileLinkResult _checkedLocalFileLinkResult(
    Map<String, Object?> reply,
    List<Map<String, Object?>> events,
    String fileId,
    String op,
  ) {
    final applied = _expectApplied(reply);
    _expectNullChange(applied, op);
    _expectNoEvents(events, op);
    final value = applied['value'];
    if (value is! Map) {
      throw BridgeProtocolException('$op reply carries no value');
    }
    final map = value.cast<String, Object?>();
    _expectValueKeys(
      map,
      _localFileLinkedValueKeys,
      _localFileLinkedValueKeys,
      '$op value',
    );
    final replyFileId = map['file_id'];
    if (replyFileId is! String || replyFileId != fileId) {
      throw BridgeProtocolException(
        '$op file_id $replyFileId does not match $fileId',
      );
    }
    final linked = map['linked'];
    if (linked is! bool || !linked) {
      throw BridgeProtocolException('$op linked is not the literal true');
    }
    return LocalFileLinkResult(fileId: replyFileId, linked: linked);
  }

  /// Validates a `local_file.revoke`/`local_file.remove` reply. The value
  /// must carry exactly `{file_id}` for the requested file; these ops never
  /// emit events. Returns the confirmed file identity.
  String _checkedLocalFileIdResult(
    Map<String, Object?> reply,
    List<Map<String, Object?>> events,
    String fileId,
    String op,
  ) {
    final applied = _expectApplied(reply);
    _expectNullChange(applied, op);
    _expectNoEvents(events, op);
    final value = applied['value'];
    if (value is! Map) {
      throw BridgeProtocolException('$op reply carries no value');
    }
    final map = value.cast<String, Object?>();
    _expectValueKeys(
      map,
      _localFileIdValueKeys,
      _localFileIdValueKeys,
      '$op value',
    );
    final replyFileId = map['file_id'];
    if (replyFileId is! String || replyFileId != fileId) {
      throw BridgeProtocolException(
        '$op file_id $replyFileId does not match $fileId',
      );
    }
    return replyFileId;
  }

  /// Validates a `local_file.list` reply. The value must carry exactly
  /// `{revision, total, has_more, rows}` with well-formed track-only rows in
  /// ascending file ID order; when [expectedRevision] was supplied the
  /// returned revision must match it. local_file.list never emits events.
  LocalFileListResult _checkedLocalFileListResult(
    Map<String, Object?> reply,
    List<Map<String, Object?>> events,
    String? expectedRevision,
  ) {
    const op = 'local_file.list';
    final applied = _expectApplied(reply);
    _expectNullChange(applied, op);
    _expectNoEvents(events, op);
    final value = applied['value'];
    if (value is! Map) {
      throw BridgeProtocolException('$op reply carries no value');
    }
    final map = value.cast<String, Object?>();
    _expectValueKeys(
      map,
      _localFileListValueKeys,
      _localFileListValueKeys,
      '$op value',
    );
    final revision = map['revision'];
    final total = map['total'];
    final hasMore = map['has_more'];
    final rawRows = map['rows'];
    if (revision is! String ||
        total is! String ||
        hasMore is! bool ||
        rawRows is! List) {
      throw BridgeProtocolException('$op value has bad fields');
    }
    if (expectedRevision != null && revision != expectedRevision) {
      throw BridgeProtocolException(
        '$op revision $revision does not match $expectedRevision',
      );
    }
    final rows = <LocalFileRow>[];
    for (var i = 0; i < rawRows.length; i++) {
      final raw = rawRows[i];
      if (raw is! Map) {
        throw BridgeProtocolException('$op.rows[$i] is not an object');
      }
      final rowMap = raw.cast<String, Object?>();
      final rowPath = '$op.rows[$i]';
      _expectValueKeys(rowMap, _localFileRowKeys, _localFileRowKeys, rowPath);
      final fileId = rowMap['file_id'];
      if (fileId is! String) {
        throw BridgeProtocolException('$rowPath has bad fields');
      }
      final item = _parseItem(rowMap['item'], '$rowPath.item');
      if (item.kind != 'track') {
        throw BridgeProtocolException('$rowPath item $item is not a track');
      }
      rows.add(LocalFileRow(fileId: fileId, item: item));
    }
    return LocalFileListResult(
      revision: revision,
      total: total,
      hasMore: hasMore,
      rows: rows,
    );
  }

  LocalFileVerification _parseLocalFileVerification(Object? value, String path) {
    if (value is! Map) {
      throw BridgeProtocolException('$path is not an object');
    }
    final map = value.cast<String, Object?>();
    final session = map['session'];
    final serial = map['serial'];
    if (session is! String || serial is! String) {
      throw BridgeProtocolException('$path fields are not strings');
    }
    return LocalFileVerification(session, serial);
  }

  LoadRef _parseLoad(Object? value, String path) {
    if (value is! Map) {
      throw BridgeProtocolException('$path is not an object');
    }
    final map = value.cast<String, Object?>();
    final session = map['session'];
    final serial = map['serial'];
    if (session is! String || serial is! String) {
      throw BridgeProtocolException('$path fields are not strings');
    }
    return LoadRef(session, serial);
  }

  ItemRef _parseItem(Object? value, String path) {
    if (value is! Map) {
      throw BridgeProtocolException('$path is not an object');
    }
    final map = value.cast<String, Object?>();
    final kind = map['kind'];
    final id = map['id'];
    if (kind is! String || id is! String) {
      throw BridgeProtocolException('$path fields are not strings');
    }
    return ItemRef(kind, id);
  }
}

/// Builds the `{job, source_id, attempt}` args shared by the ticket-fenced
/// download ops (pause, resume, cancel, remove).
Map<String, Object?> _downloadTicketArgs(
  String job,
  String sourceId,
  DownloadAttemptRef attempt,
) => <String, Object?>{
  'job': job,
  'source_id': sourceId,
  'attempt': <String, Object?>{
    'job': attempt.job,
    'serial': attempt.serial,
  },
};

void _validateU64(String value, String name) {
  if (value.isEmpty ||
      (value.length > 1 && value.startsWith('0')) ||
      value.length > 20 ||
      value.codeUnits.any((unit) => unit < 48 || unit > 57) ||
      BigInt.parse(value) > _maxU64) {
    throw ArgumentError.value(
      value,
      name,
      'must be a canonical unsigned 64-bit decimal string',
    );
  }
}
