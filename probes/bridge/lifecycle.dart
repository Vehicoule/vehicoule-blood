import 'dart:async';

import 'client.dart';

/// Serialize host transitions with user intentions. An accepted absolute value
/// stays ordered before a later resume, even while the transport is stalled.
class ShellLifecycle {
  ShellLifecycle(this.client, this.session, this.item);
  final BridgeClient client;
  final String session;
  final ItemRef item;
  Future<void> _tail = Future.value();
  LoadRef? _activeLoad;
  bool _closed = false;

  Future<T> _queue<T>(Future<T> Function() work) {
    if (_closed) return Future.error(BridgeRetiredException('disposed'));
    final result = _tail.then((_) => work());
    _tail = result.then<void>((_) {}, onError: (Object _) {});
    return result;
  }

  Future<AttachSnapshot> _attach() async {
    await client.reconnect(session);
    final state = await client.attach();
    if (state.playing?.kind != item.kind ||
        state.playing?.id != item.id ||
        state.active == null) {
      throw BridgeProtocolException('Unexpected fixture selection');
    }
    _activeLoad = state.active!.load;
    return state;
  }

  Future<AttachSnapshot> resume() => _queue(_attach);

  Future<FavoriteResult> setFavorite(bool target) => _queue(() async {
    try {
      return await client.setFavorite(item, target);
    } on BridgeRefusedException catch (error) {
      if (error.refusal != 'stale_client') rethrow;
      final state = await _attach();
      if (state.favorite == target) return const FavoriteResult(changed: false);
      return client.setFavorite(item, target);
    }
  });

  Future<SeekResult> seek(String targetMs) => _queue(() async {
    final load = _activeLoad ?? (await _attach()).active!.load;
    try {
      return await client.seek(load, targetMs);
    } on BridgeRefusedException catch (error) {
      if (error.refusal != 'stale_client' && error.refusal != 'stale_load') {
        rethrow;
      }
      final state = await _attach();
      return client.seek(state.active!.load, targetMs);
    }
  });

  /// Reports a backend position sample for the active load, recovering via
  /// reattach on stale_client or stale_load exactly like [seek].
  Future<PositionResult> reportPosition(String ms) => _queue(() async {
    final load = _activeLoad ?? (await _attach()).active!.load;
    try {
      return await client.reportPosition(load, ms);
    } on BridgeRefusedException catch (error) {
      if (error.refusal != 'stale_client' && error.refusal != 'stale_load') {
        rethrow;
      }
      final state = await _attach();
      return client.reportPosition(state.active!.load, ms);
    }
  });

  Future<void> dispose() {
    if (!_closed) {
      _closed = true;
      _tail = _tail.then((_) {
        _activeLoad = null;
        client.detach();
      });
    }
    return _tail;
  }
}
