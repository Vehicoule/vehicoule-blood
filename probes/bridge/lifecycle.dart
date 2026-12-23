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

  Future<void> dispose() {
    if (!_closed) {
      _closed = true;
      _tail = _tail.then((_) => client.detach());
    }
    return _tail;
  }
}
