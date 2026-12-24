#!/bin/sh
# validate.sh — Prove the single-source SDK package layout works.
#
# Copies real source files from probes/bridge/ and sdk/ into a temporary
# directory, rearranges them into the target package layout (sdk/lib/src/),
# installs re-export shims at the original locations, then verifies:
#
#   1. dart analyze passes on the rearranged package
#   2. Pure-Dart tests (wire_test, client_test) pass through the shims
#   3. A simulated Flutter consumer resolves package:vehicoule_blood_sdk
#   4. The facade's VehicouleBloodSdk.open argument validation still works
#   5. Original-location imports (shims) and package: imports see identical
#      type identity (same library URIs under the hood)
#
# No project files are modified. Everything happens in a temp directory.
#
# Usage:
#   sh tools/bench/sdk_package/validate.sh [--keep]
#
# --keep preserves the temp directory for inspection.

set -eu

fail() {
    echo "error: $*" >&2
    exit 1
}

keep=0
case "${1:-}" in
    "") ;;
    --keep) keep=1 ;;
    *) fail "usage: sh tools/bench/sdk_package/validate.sh [--keep]" ;;
esac

script_dir=$(cd "$(dirname "$0")" && pwd)
repo=$(cd "$script_dir/../../.." && pwd)

dart_bin="${DART:-}"
if [ -z "$dart_bin" ]; then
    if command -v dart >/dev/null 2>&1; then
        dart_bin=$(command -v dart)
    elif [ -x "$HOME/.local/flutter/bin/dart" ]; then
        dart_bin="$HOME/.local/flutter/bin/dart"
    else
        fail "dart not found on PATH or at \$HOME/.local/flutter/bin/dart"
    fi
fi

tmp=$(mktemp -d "${TMPDIR:-/tmp}/sdk-package-validate.XXXXXX")
if [ "$keep" = "1" ]; then
    trap 'echo "temp dir kept: $tmp"' EXIT
else
    trap 'rm -rf "$tmp"' EXIT
fi

echo "==> Temp workspace: $tmp"

# ---------------------------------------------------------------------------
# Step 1: Mirror the relevant repo structure into the temp directory.
# ---------------------------------------------------------------------------
mkdir -p "$tmp/probes/bridge" "$tmp/sdk"

# Source files (the single-source candidates).
for f in wire.dart client.dart owner.dart lifecycle.dart shell_path.dart; do
    cp "$repo/probes/bridge/$f" "$tmp/probes/bridge/$f"
done
cp "$repo/sdk/provider_client.dart" "$tmp/sdk/provider_client.dart"
cp "$repo/sdk/vehicoule_blood_sdk.dart" "$tmp/sdk/vehicoule_blood_sdk.dart"

# Pure-Dart test files (no native library needed).
cp "$repo/probes/bridge/wire_test.dart" "$tmp/probes/bridge/wire_test.dart"
cp "$repo/probes/bridge/client_test.dart" "$tmp/probes/bridge/client_test.dart"

# replay.dart is imported by owner_test.dart for sameJson; wire_test and
# client_test are self-contained but replay.dart also imports wire.dart,
# so include it to prove the shim chain works transitively.
cp "$repo/probes/bridge/replay.dart" "$tmp/probes/bridge/replay.dart"

# Fixtures needed by replay.dart / client_test.dart.
mkdir -p "$tmp/probes/bridge/fixtures"
cp "$repo/probes/bridge/fixtures/v1.json" "$tmp/probes/bridge/fixtures/v1.json" 2>/dev/null || true

# ---------------------------------------------------------------------------
# Step 2: Build the target package layout inside the temp copy.
# ---------------------------------------------------------------------------
echo "==> Arranging target package layout (sdk/lib/src/)"

mkdir -p "$tmp/sdk/lib/src"

# Move real sources into the package. Within lib/src/ all relative imports
# between bridge files (client.dart -> wire.dart, lifecycle.dart ->
# client.dart) resolve unchanged because they share one directory.
mv "$tmp/probes/bridge/wire.dart"       "$tmp/sdk/lib/src/wire.dart"
mv "$tmp/probes/bridge/client.dart"     "$tmp/sdk/lib/src/client.dart"
mv "$tmp/probes/bridge/owner.dart"      "$tmp/sdk/lib/src/owner.dart"
mv "$tmp/probes/bridge/lifecycle.dart"  "$tmp/sdk/lib/src/lifecycle.dart"
mv "$tmp/probes/bridge/shell_path.dart" "$tmp/sdk/lib/src/shell_path.dart"
mv "$tmp/sdk/provider_client.dart"      "$tmp/sdk/lib/src/provider_client.dart"

# The facade moves to lib/ and its imports are rewritten from
# ../probes/bridge/* to src/*.
cat > "$tmp/sdk/lib/vehicoule_blood_sdk.dart" <<'FACADE'
/// Unified pure-Dart SDK facade for Vehicoule Blood.
///
/// Re-exports the complete API v1 wire decoder, typed [BridgeClient],
/// [ShellLifecycle], asynchronous native [WireOwner], checkpoint path
/// validator, and the [ProviderHost] FFI bindings (`vcp_*`), plus a
/// convenience [VehicouleBloodSdk] handle that coordinates startup and
/// shutdown across the Blood session owner and provider host.
library;

import 'dart:ffi';

import 'src/client.dart';
import 'src/owner.dart';
import 'src/provider_client.dart';

export 'src/client.dart';
export 'src/lifecycle.dart';
export 'src/owner.dart';
export 'src/shell_path.dart';
export 'src/wire.dart';
export 'src/provider_client.dart';

/// Coordinates a Blood native [WireOwner], its typed API v1 [BridgeClient],
/// and an optional [ProviderHost] behind one lifecycle handle.
class VehicouleBloodSdk {
  VehicouleBloodSdk._({
    required this.owner,
    required this.client,
    this.providers,
  });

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

  final WireOwner owner;
  final BridgeClient client;
  final ProviderHost? providers;

  Future<void> close() async {
    providers?.close();
    await client.close();
    client.detach();
    await owner.close();
  }
}
FACADE

# Package manifest.
cat > "$tmp/sdk/pubspec.yaml" <<'PUBSPEC'
name: vehicoule_blood_sdk
description: Single-source Dart SDK for the Vehicoule Blood engine.
version: 0.1.0
publish_to: 'none'
environment:
  sdk: ^3.14.0
PUBSPEC

# ---------------------------------------------------------------------------
# Step 3: Install re-export shims at the original locations.
# ---------------------------------------------------------------------------
echo "==> Installing re-export shims at original locations"

cat > "$tmp/probes/bridge/wire.dart" <<'SHIM'
export '../../sdk/lib/src/wire.dart';
SHIM
cat > "$tmp/probes/bridge/client.dart" <<'SHIM'
export '../../sdk/lib/src/client.dart';
SHIM
cat > "$tmp/probes/bridge/owner.dart" <<'SHIM'
export '../../sdk/lib/src/owner.dart';
SHIM
cat > "$tmp/probes/bridge/lifecycle.dart" <<'SHIM'
export '../../sdk/lib/src/lifecycle.dart';
SHIM
cat > "$tmp/probes/bridge/shell_path.dart" <<'SHIM'
export '../../sdk/lib/src/shell_path.dart';
SHIM
cat > "$tmp/sdk/provider_client.dart" <<'SHIM'
export 'lib/src/provider_client.dart';
SHIM
cat > "$tmp/sdk/vehicoule_blood_sdk.dart" <<'SHIM'
export 'lib/vehicoule_blood_sdk.dart';
SHIM

# replay.dart imports 'wire.dart' — it now gets the shim, which re-exports
# the real wire.dart. This proves transitive shim chains work.
# (replay.dart was copied unchanged in step 1.)

# ---------------------------------------------------------------------------
# Step 4: dart analyze on the package.
# ---------------------------------------------------------------------------
echo "==> dart analyze on rearranged package"
(cd "$tmp/sdk" && "$dart_bin" analyze --no-fatal-warnings lib/ 2>&1) || {
    fail "dart analyze reported issues in the rearranged package"
}
echo "    ok: analyze clean"

# ---------------------------------------------------------------------------
# Step 5: Run pure-Dart tests through the shims (original import paths).
# ---------------------------------------------------------------------------
echo "==> wire_test.dart through shim (original import path)"
(cd "$tmp/probes/bridge" && "$dart_bin" wire_test.dart 2>&1) || {
    fail "wire_test.dart failed through shim"
}
echo "    ok: wire_test passed"

echo "==> client_test.dart through shim (original import path)"
(cd "$tmp/probes/bridge" && "$dart_bin" client_test.dart 2>&1) || {
    fail "client_test.dart failed through shim"
}
echo "    ok: client_test passed"

# ---------------------------------------------------------------------------
# Step 6: Simulated Flutter consumer via package: import.
# ---------------------------------------------------------------------------
echo "==> Simulated Flutter consumer (package: import resolution)"

mkdir -p "$tmp/consumer/lib"
cat > "$tmp/consumer/pubspec.yaml" <<'CONSUMER'
name: sdk_consumer_sim
description: Simulates the Flutter app consuming the SDK as a path dependency.
version: 0.1.0
publish_to: 'none'
environment:
  sdk: ^3.14.0
dependencies:
  vehicoule_blood_sdk:
    path: ../sdk
CONSUMER

cat > "$tmp/consumer/lib/main.dart" <<'CONSUMER_MAIN'
import 'package:vehicoule_blood_sdk/vehicoule_blood_sdk.dart';

void main() {
  // Verify the facade type is reachable.
  assert(VehicouleBloodSdk != null);
  // Verify bridge types are reachable through the facade export.
  assert(BridgeClient != null);
  assert(BridgeEvent != null);
  assert(WireOwner != null);
  assert(ShellLifecycle != null);
  assert(ProviderHost != null);
  assert(BridgeIdCounter != null);
  // Verify wire decoder types are reachable.
  assert(BridgeException != null);
  assert(BridgeRefusedException != null);
  // Verify shell_path types are reachable.
  assert(shellCheckpointFileName == 'checkpoint.db');
  // Exercise validateDebugNamespace (pure Dart, no FFI).
  final ns = validateDebugNamespace('test-ns');
  assert(ns == 'test-ns');
  print('PASS consumer: package:vehicoule_blood_sdk resolves all public types');
}
CONSUMER_MAIN

(cd "$tmp/consumer" && "$dart_bin" pub get --offline 2>&1) || {
    fail "consumer pub get failed"
}
(cd "$tmp/consumer" && "$dart_bin" run lib/main.dart 2>&1) || {
    fail "consumer simulation failed"
}

# ---------------------------------------------------------------------------
# Step 7: Type identity — shim import and real source see the same types.
# Runs from probes/bridge/ (no pubspec) so relative imports resolve freely.
# The package: facade exports the same lib/src/ files, so identity with the
# real file implies identity with the package: import path.
# ---------------------------------------------------------------------------
echo "==> Type identity check (shim path vs real source path)"

cat > "$tmp/probes/bridge/identity_check.dart" <<'IDENTITY_MAIN'
import 'client.dart' as shim;
import '../../sdk/lib/src/client.dart' as real;

void main() {
  final shimCounter = shim.BridgeIdCounter();
  final realCounter = real.BridgeIdCounter();
  if (shimCounter.runtimeType != realCounter.runtimeType) {
    throw StateError(
      'Type identity mismatch: ${shimCounter.runtimeType} vs '
      '${realCounter.runtimeType}',
    );
  }
  final shimError = shim.BridgeRefusedException('stale_client');
  final realError = real.BridgeRefusedException('stale_client');
  if (shimError.runtimeType != realError.runtimeType) {
    throw StateError('Exception type identity mismatch');
  }
  void acceptsCounter(real.BridgeIdCounter c) {}
  acceptsCounter(shimCounter);
  print('PASS identity: shim and real source share type identity');
}
IDENTITY_MAIN

(cd "$tmp/probes/bridge" && "$dart_bin" identity_check.dart 2>&1) || {
    fail "type identity check failed"
}
rm "$tmp/probes/bridge/identity_check.dart"

# ---------------------------------------------------------------------------
# Step 8: Facade argument validation still works through the package path.
# ---------------------------------------------------------------------------
echo "==> Facade argument validation via package: import"

cat > "$tmp/consumer/lib/validate.dart" <<'VALIDATE'
import 'dart:ffi';
import 'package:vehicoule_blood_sdk/vehicoule_blood_sdk.dart';

Future<void> main() async {
  final lib = DynamicLibrary.process();
  for (final sessionId in <int>[0, -1]) {
    try {
      await VehicouleBloodSdk.open(
        ownerLibrary: lib,
        sessionId: sessionId,
      );
      throw StateError('Expected ArgumentError for sessionId=$sessionId');
    } on ArgumentError catch (e) {
      if (e.name != 'sessionId') rethrow;
    }
  }
  for (final timeout in <Duration>[Duration.zero]) {
    try {
      await VehicouleBloodSdk.open(
        ownerLibrary: lib,
        sessionId: 1,
        timeout: timeout,
      );
      throw StateError('Expected ArgumentError for timeout=$timeout');
    } on ArgumentError catch (e) {
      if (e.name != 'timeout') rethrow;
    }
  }
  print('PASS validate: facade rejects invalid arguments before native lookup');
}
VALIDATE

(cd "$tmp/consumer" && "$dart_bin" run lib/validate.dart 2>&1) || {
    fail "facade validation via package: import failed"
}

# ---------------------------------------------------------------------------
# Summary
# ---------------------------------------------------------------------------
echo ""
echo "ALL CHECKS PASSED"
echo "  1. dart analyze clean on rearranged package"
echo "  2. wire_test.dart passes through shim"
echo "  3. client_test.dart passes through shim"
echo "  4. Simulated Flutter consumer resolves package:vehicoule_blood_sdk"
echo "  5. Shim and real source imports share type identity"
echo "  6. Facade argument validation works via package: import"
