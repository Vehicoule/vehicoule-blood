/// Unified pure-Dart SDK facade for Vehicoule Blood.
///
/// Re-exports the complete API v1 wire decoder, typed [BridgeClient],
/// [ShellLifecycle], asynchronous native [WireOwner], checkpoint path
/// validator, and the [ProviderHost] FFI bindings (`vcp_*`), plus a
/// convenience [VehicouleBloodSdk] handle that coordinates startup and
/// shutdown across the Blood session owner and provider host.
library;

import 'dart:ffi';

import '../probes/bridge/client.dart';
import '../probes/bridge/owner.dart';
import 'provider_client.dart';

export '../probes/bridge/client.dart';
export '../probes/bridge/lifecycle.dart';
export '../probes/bridge/owner.dart';
export '../probes/bridge/shell_path.dart';
export '../probes/bridge/wire.dart';
export 'provider_client.dart';

/// Coordinates a Blood native [WireOwner], its typed API v1 [BridgeClient],
/// and an optional [ProviderHost] behind one lifecycle handle.
class VehicouleBloodSdk {
  VehicouleBloodSdk._({
    required this.owner,
    required this.client,
    this.providers,
  });

  /// Opens a Blood session owner from [ownerLibrary] (typically
  /// `libvehicoule_owner.dylib` on macOS or `libvehicoule_owner.so` on
  /// Android), connects and attaches a [BridgeClient], and optionally opens a
  /// [ProviderHost] when [providerLibrary] is provided.
  static Future<VehicouleBloodSdk> open({
    required DynamicLibrary ownerLibrary,
    required int sessionId,
    bool shell = false,
    String? checkpointPath,
    Duration timeout = const Duration(seconds: 5),
    void Function(BridgeEvent event)? onEvent,
    BridgeIdCounter? ids,
    DynamicLibrary? providerLibrary,
    String? providerTrustDir,
    bool providerLiveMode = false,
  }) async {
    if (sessionId <= 0) {
      throw ArgumentError.value(sessionId, 'sessionId', 'must be positive');
    }
    if (timeout <= Duration.zero) {
      throw ArgumentError.value(timeout, 'timeout', 'must be positive');
    }
    final owner = WireOwner(
      ownerLibrary,
      sessionId,
      shell: shell,
      checkpoint: checkpointPath,
    );
    BridgeClient? client;
    ProviderHost? providers;
    try {
      final newClient = BridgeClient(
        owner.exchange,
        timeout: timeout,
        onEvent: onEvent,
        ids: ids,
      );
      client = newClient;
      await newClient.connect('$sessionId');
      await newClient.attach();
      if (providerLibrary != null) {
        providers = ProviderHost.open(
          providerLibrary,
          trustDir: providerTrustDir,
          liveMode: providerLiveMode,
        );
      }
      return VehicouleBloodSdk._(
        owner: owner,
        client: newClient,
        providers: providers,
      );
    } catch (_) {
      providers?.close();
      await client?.close();
      client?.detach();
      await owner.close();
      rethrow;
    }
  }

  /// Asynchronous native Blood owner-thread handle.
  final WireOwner owner;

  /// Connected and attached API v1 wire client backed by [owner].
  final BridgeClient client;

  /// Optional native provider host FFI client (`vcp_*`).
  final ProviderHost? providers;

  /// Detaches and closes the wire client, provider host (if opened), and
  /// native Blood owner cleanly.
  Future<void> close() async {
    providers?.close();
    await client.close();
    client.detach();
    await owner.close();
  }
}
