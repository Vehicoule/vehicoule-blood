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
/// `playback.pause`, `playback.next`, `playback.previous`).
class PlaybackResult {
  const PlaybackResult({required this.changed, this.playing, this.active});

  /// Whether the host applied a playback transition; false for a boundary
  /// no-op (`playback.next` / `playback.previous` at the queue edge).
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
  }) : entries = List<QueueRow>.unmodifiable(entries);

  /// Every queue occurrence in playback order.
  final List<QueueRow> entries;

  /// The currently selected queue occurrence, if any.
  final LoadRef? selected;

  /// The active playback load and position, if playing.
  final ActivePlayback? active;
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

  /// Reads all queue occurrences, the selected entry, and active playback
  /// through API v1 `queue.list`. Read-only; requires a prior [attach].
  Future<QueueListResult> queueList() async {
    final session = _requireSession();
    if (_generation == null) {
      throw StateError('attach before sending client-scoped commands');
    }
    QueueListResult? result;
    await _send(
      'queue.list',
      <String, Object?>{},
      withClient: true,
      check: (reply, _) {
        result = _checkedQueueListResult(reply, session);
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
  /// to the connection [session].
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
    return QueueListResult(
      entries: entries,
      selected: selected,
      active: active,
    );
  }

  /// Validates a `queue.enqueue` reply and every `enqueued` event arriving
  /// with it. The reply and events must carry [trackId] and the minted
  /// occurrence identity on [session].
  QueueEnqueueResult _checkedQueueEnqueueResult(
    Map<String, Object?> reply,
    List<Map<String, Object?>> events,
    String session,
    String trackId,
  ) {
    final applied = _expectApplied(reply);
    final change = applied['change'];
    if (change is! Map) {
      throw BridgeProtocolException('queue.enqueue returned no change object');
    }
    final changeMap = change.cast<String, Object?>();
    if (changeMap['kind'] != 'enqueued') {
      throw BridgeProtocolException(
        'queue.enqueue returned change kind ${changeMap['kind']}',
      );
    }
    final entry = _parseLoad(changeMap['entry'], 'queue.enqueue.change.entry');
    if (entry.session != session) {
      throw BridgeProtocolException(
        'queue.enqueue entry session ${entry.session} does not match $session',
      );
    }
    final replyTrackId = changeMap['track_id'];
    final queueLen = changeMap['queue_len'];
    if (replyTrackId is! String || queueLen is! String) {
      throw BridgeProtocolException(
        'queue.enqueue change fields are not strings',
      );
    }
    if (replyTrackId != trackId) {
      throw BridgeProtocolException(
        'queue.enqueue track_id $replyTrackId does not match $trackId',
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
