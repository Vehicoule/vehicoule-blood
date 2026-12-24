#!/bin/sh
# Test harness for sdk/check_bridge_sync.sh.
#
# Runs the sync script against temporary fixture directories covering:
#   1. check mode with matching files (exit 0)
#   2. check mode with behavioral drift (exit 1, diff reported)
#   3. check mode with formatting-only drift (exit 0 after canonical format)
#   4. write mode regenerates vendored copies from canonical sources
#   5. round-trip: write then check passes
#   6. import rewrite correctness (wire.dart -> blood_wire.dart)
#   7. missing canonical file (exit 2)
#   8. missing vendored file (exit 2)
#   9. symlink refusal in write mode (exit 2)
#  10. mutual exclusion of --check and --write (exit 2)
#
# Usage:
#   sh sdk/check_bridge_sync_test.sh
#
# Environment:
#   DART  Dart executable (falls back to PATH or ~/.local/flutter/bin/dart)
set -eu

fail() {
    printf 'error: %s\n' "$*" >&2
    exit 2
}

script_dir=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd -P) ||
    fail 'could not locate the script directory'
repo_root=$(CDPATH= cd -- "$script_dir/.." && pwd -P) ||
    fail 'could not locate the repository root'
sync_script="$script_dir/check_bridge_sync.sh"

[ -f "$sync_script" ] || fail "sync script not found: $sync_script"

if [ -n "${DART:-}" ]; then
    dart_bin=$(command -v "$DART" 2>/dev/null) || fail "Dart not found: $DART"
elif command -v dart >/dev/null 2>&1; then
    dart_bin=$(command -v dart)
else
    dart_bin=
    for candidate in "${HOME:-}/.local/flutter/bin/dart" /Users/btw/.local/flutter/bin/dart; do
        if [ -x "$candidate" ]; then
            dart_bin=$candidate
            break
        fi
    done
    [ -n "$dart_bin" ] || fail 'dart not found; set DART'
fi

tmp=$(mktemp -d "${TMPDIR:-/tmp}/check-bridge-sync-test.XXXXXX") ||
    fail 'could not create a temporary directory'
trap 'rm -rf "$tmp"' EXIT HUP INT TERM

passed=0
failed=0

report() {
    if [ "$1" -eq 0 ]; then
        passed=$((passed + 1))
        printf 'ok: %s\n' "$2"
    else
        failed=$((failed + 1))
        printf 'FAIL: %s\n' "$2" >&2
    fi
}

# --- Fixture setup -----------------------------------------------------------
#
# Build a minimal fake repo layout:
#   $tmp/repo/probes/bridge/{client,wire,owner,shell_path}.dart
#   $tmp/repo/sdk/provider_client.dart
#   $tmp/flutter/lib/blood/blood_{client,wire,owner,shell_path,provider_client}.dart

setup_fixture() {
    fixture=$1
    rm -rf "$fixture"
    mkdir -p "$fixture/repo/probes/bridge" "$fixture/repo/sdk" "$fixture/flutter/lib/blood"

    # Canonical wire.dart: minimal valid Dart
    cat >"$fixture/repo/probes/bridge/wire.dart" <<'EOF'
import 'dart:convert';

const Set<String> kRequired = <String>{'v', 'kind', 'id'};

String encodeCommand(String kind, Map<String, Object?> fields) {
  return jsonEncode(<String, Object?>{'kind': kind, ...fields});
}
EOF

    # Canonical client.dart: imports wire.dart
    cat >"$fixture/repo/probes/bridge/client.dart" <<'EOF'
import 'dart:async';
import 'dart:convert';

import 'wire.dart';

/// Reusable pure Dart client for the v1 wire protocol ([wire.dart]).
class BridgeClient {
  BridgeClient(this._exchange);

  final Future<List<String>> Function(String command) _exchange;

  Future<void> connect(String session) async {
    await _exchange(encodeCommand('connect', <String, Object?>{'session': session}));
  }
}
EOF

    # Canonical owner.dart
    cat >"$fixture/repo/probes/bridge/owner.dart" <<'EOF'
import 'dart:ffi';

class WireOwner {
  WireOwner(this.library, this.sessionId);

  final DynamicLibrary library;
  final int sessionId;
}
EOF

    # Canonical shell_path.dart
    cat >"$fixture/repo/probes/bridge/shell_path.dart" <<'EOF'
import 'dart:io';

final RegExp debugNamespacePattern = RegExp(r'^[A-Za-z0-9_-][A-Za-z0-9._-]{0,127}$');

bool isValidNamespace(String value) => debugNamespacePattern.hasMatch(value);
EOF

    # Canonical provider_client.dart
    cat >"$fixture/repo/sdk/provider_client.dart" <<'EOF'
import 'dart:ffi';

class ProviderHost {
  ProviderHost(this.library);

  final DynamicLibrary library;
}
EOF
}

# Copy canonical files to vendored locations with proper import rewrites.
# This simulates a perfectly synced state.
sync_fixture() {
    fixture=$1
    export PATH="$(dirname "$dart_bin"):$PATH"

    # wire: no rewrites
    cp "$fixture/repo/probes/bridge/wire.dart" "$fixture/flutter/lib/blood/blood_wire.dart"
    # owner: no rewrites
    cp "$fixture/repo/probes/bridge/owner.dart" "$fixture/flutter/lib/blood/blood_owner.dart"
    # shell_path: no rewrites
    cp "$fixture/repo/probes/bridge/shell_path.dart" "$fixture/flutter/lib/blood/blood_shell_path.dart"
    # provider: no rewrites
    cp "$fixture/repo/sdk/provider_client.dart" "$fixture/flutter/lib/blood/blood_provider_client.dart"
    # client: rewrite wire.dart -> blood_wire.dart (imports and doc comments)
    sed -e "s|'wire.dart'|'blood_wire.dart'|g" -e "s|\[wire.dart\]|[blood_wire.dart]|g" \
        "$fixture/repo/probes/bridge/client.dart" \
        >"$fixture/flutter/lib/blood/blood_client.dart"

    # Format all vendored copies at page width 100 to match canonical formatting
    for f in "$fixture/flutter/lib/blood/"*.dart; do
        "$dart_bin" format --output=write --show=none --summary=none \
            --language-version=latest --page-width=100 --trailing-commas=automate "$f" 2>/dev/null
    done
    # Also format canonical copies at page width 100
    for f in "$fixture/repo/probes/bridge/"*.dart "$fixture/repo/sdk/"*.dart; do
        "$dart_bin" format --output=write --show=none --summary=none \
            --language-version=latest --page-width=100 --trailing-commas=automate "$f" 2>/dev/null
    done
}

# Run the sync script against a fixture. The script resolves paths relative
# to its own location, so we copy it into the fixture repo.
run_sync() {
    fixture=$1
    shift
    mkdir -p "$fixture/repo/sdk"
    cp "$sync_script" "$fixture/repo/sdk/check_bridge_sync.sh"
    sh "$fixture/repo/sdk/check_bridge_sync.sh" --flutter "$fixture/flutter" "$@"
}

# --- Test 1: check mode with matching files ----------------------------------
echo "--- Test 1: check mode, all synced ---"
setup_fixture "$tmp/t1"
sync_fixture "$tmp/t1"
if run_sync "$tmp/t1" --check >"$tmp/t1.log" 2>&1; then
    report 0 "check mode passes when all adapters are synced"
else
    cat "$tmp/t1.log" >&2
    report 1 "check mode passes when all adapters are synced"
fi

# --- Test 2: check mode with behavioral drift --------------------------------
echo "--- Test 2: check mode, behavioral drift in client ---"
setup_fixture "$tmp/t2"
sync_fixture "$tmp/t2"
# Introduce a behavioral change: use null-aware syntax instead of if-element
cat >"$tmp/t2/flutter/lib/blood/blood_client.dart" <<'EOF'
import 'dart:async';
import 'dart:convert';

import 'blood_wire.dart';

/// Reusable pure Dart client for the v1 wire protocol ([blood_wire.dart]).
class BridgeClient {
  BridgeClient(this._exchange);

  final Future<List<String>> Function(String command) _exchange;

  Future<void> connect(String session) async {
    await _exchange(encodeCommand('connect', <String, Object?>{'session': ?session}));
  }
}
EOF
"$dart_bin" format --output=write --show=none --summary=none \
    --language-version=latest --page-width=100 --trailing-commas=automate \
    "$tmp/t2/flutter/lib/blood/blood_client.dart" 2>/dev/null
if run_sync "$tmp/t2" --check >"$tmp/t2.log" 2>&1; then
    report 1 "check mode rejects behavioral drift (expected exit 1)"
else
    rc=$?
    if [ "$rc" -eq 1 ] && grep -q 'drift detected' "$tmp/t2.log"; then
        report 0 "check mode rejects behavioral drift (exit 1, diff reported)"
    else
        cat "$tmp/t2.log" >&2
        report 1 "check mode rejects behavioral drift (unexpected exit $rc)"
    fi
fi

# --- Test 3: check mode with formatting-only drift ---------------------------
echo "--- Test 3: check mode, formatting-only drift ---"
setup_fixture "$tmp/t3"
sync_fixture "$tmp/t3"
# Reformat vendored wire at default page width 80 (formatting-only difference)
"$dart_bin" format --output=write --show=none --summary=none \
    --language-version=latest --page-width=80 --trailing-commas=automate \
    "$tmp/t3/flutter/lib/blood/blood_wire.dart" 2>/dev/null
if run_sync "$tmp/t3" --check >"$tmp/t3.log" 2>&1; then
    report 0 "check mode tolerates formatting-only drift (canonical format normalizes)"
else
    cat "$tmp/t3.log" >&2
    report 1 "check mode tolerates formatting-only drift"
fi

# --- Test 4: write mode regenerates vendored copies --------------------------
echo "--- Test 4: write mode regenerates from canonical ---"
setup_fixture "$tmp/t4"
sync_fixture "$tmp/t4"
# Corrupt the vendored client with behavioral drift
cat >"$tmp/t4/flutter/lib/blood/blood_client.dart" <<'EOF'
import 'dart:async';
import 'dart:convert';

import 'blood_wire.dart';

class BridgeClient {
  BridgeClient(this._exchange);
  final Future<List<String>> Function(String command) _exchange;
  Future<void> connect(String session) async {
    await _exchange(encodeCommand('connect', <String, Object?>{'session': ?session}));
  }
}
EOF
if run_sync "$tmp/t4" --write >"$tmp/t4.log" 2>&1; then
    # Verify the vendored client now matches the canonical (with rewrites)
    if run_sync "$tmp/t4" --check >"$tmp/t4.check.log" 2>&1; then
        report 0 "write mode regenerates vendored copies; round-trip check passes"
    else
        cat "$tmp/t4.check.log" >&2
        report 1 "write mode regenerates vendored copies; round-trip check passes"
    fi
else
    cat "$tmp/t4.log" >&2
    report 1 "write mode regenerates vendored copies"
fi

# --- Test 5: import rewrite correctness --------------------------------------
echo "--- Test 5: import rewrite correctness ---"
setup_fixture "$tmp/t5"
sync_fixture "$tmp/t5"
# Replace vendored client with valid but different Dart, then write
cat >"$tmp/t5/flutter/lib/blood/blood_client.dart" <<'EOF'
import 'dart:async';

class BridgeClient {
  BridgeClient(this._exchange);
  final Future<List<String>> Function(String command) _exchange;
}
EOF
run_sync "$tmp/t5" --write >"$tmp/t5.log" 2>&1 || true
# Verify the import was rewritten
if grep -q "import 'blood_wire.dart';" "$tmp/t5/flutter/lib/blood/blood_client.dart" &&
   grep -q '\[blood_wire.dart\]' "$tmp/t5/flutter/lib/blood/blood_client.dart" &&
   ! grep -q "import 'wire.dart';" "$tmp/t5/flutter/lib/blood/blood_client.dart"; then
    report 0 "import rewrite: wire.dart -> blood_wire.dart (import + doc comment)"
else
    cat "$tmp/t5/flutter/lib/blood/blood_client.dart" >&2
    report 1 "import rewrite: wire.dart -> blood_wire.dart"
fi

# --- Test 6: missing canonical file ------------------------------------------
echo "--- Test 6: missing canonical file ---"
setup_fixture "$tmp/t6"
sync_fixture "$tmp/t6"
rm "$tmp/t6/repo/probes/bridge/wire.dart"
if run_sync "$tmp/t6" --check >"$tmp/t6.log" 2>&1; then
    report 1 "missing canonical file rejected (expected exit 2)"
else
    rc=$?
    if [ "$rc" -eq 2 ] && grep -q 'canonical source not found' "$tmp/t6.log"; then
        report 0 "missing canonical file rejected (exit 2)"
    else
        cat "$tmp/t6.log" >&2
        report 1 "missing canonical file rejected (unexpected exit $rc)"
    fi
fi

# --- Test 7: missing vendored file -------------------------------------------
echo "--- Test 7: missing vendored file ---"
setup_fixture "$tmp/t7"
sync_fixture "$tmp/t7"
rm "$tmp/t7/flutter/lib/blood/blood_owner.dart"
if run_sync "$tmp/t7" --check >"$tmp/t7.log" 2>&1; then
    report 1 "missing vendored file rejected (expected exit 2)"
else
    rc=$?
    if [ "$rc" -eq 2 ] && grep -q 'vendored copy not found' "$tmp/t7.log"; then
        report 0 "missing vendored file rejected (exit 2)"
    else
        cat "$tmp/t7.log" >&2
        report 1 "missing vendored file rejected (unexpected exit $rc)"
    fi
fi

# --- Test 8: symlink refusal in write mode -----------------------------------
echo "--- Test 8: symlink refusal in write mode ---"
setup_fixture "$tmp/t8"
sync_fixture "$tmp/t8"
rm "$tmp/t8/flutter/lib/blood/blood_wire.dart"
ln -s "/etc/hosts" "$tmp/t8/flutter/lib/blood/blood_wire.dart"
if run_sync "$tmp/t8" --write >"$tmp/t8.log" 2>&1; then
    report 1 "symlink refusal in write mode (expected exit 2)"
else
    rc=$?
    if [ "$rc" -eq 2 ] && grep -q 'refusing to replace a symlink' "$tmp/t8.log"; then
        report 0 "symlink refusal in write mode (exit 2)"
    else
        cat "$tmp/t8.log" >&2
        report 1 "symlink refusal in write mode (unexpected exit $rc)"
    fi
fi

# --- Test 9: --check and --write are mutually exclusive ----------------------
echo "--- Test 9: mutually exclusive modes ---"
setup_fixture "$tmp/t9"
sync_fixture "$tmp/t9"
if run_sync "$tmp/t9" --check --write >"$tmp/t9.log" 2>&1; then
    report 1 "mutual exclusion of --check and --write (expected exit 2)"
else
    rc=$?
    if [ "$rc" -eq 2 ] && grep -q 'mutually exclusive' "$tmp/t9.log"; then
        report 0 "mutual exclusion of --check and --write (exit 2)"
    else
        cat "$tmp/t9.log" >&2
        report 1 "mutual exclusion of --check and --write (unexpected exit $rc)"
    fi
fi

# --- Test 10: write mode is idempotent ---------------------------------------
echo "--- Test 10: write mode idempotency ---"
setup_fixture "$tmp/t10"
sync_fixture "$tmp/t10"
run_sync "$tmp/t10" --write >"$tmp/t10.first.log" 2>&1 || true
# Capture checksums after first write
first_sum=$(cat "$tmp/t10/flutter/lib/blood/"*.dart | shasum -a 256)
run_sync "$tmp/t10" --write >"$tmp/t10.second.log" 2>&1 || true
second_sum=$(cat "$tmp/t10/flutter/lib/blood/"*.dart | shasum -a 256)
if [ "$first_sum" = "$second_sum" ]; then
    report 0 "write mode is idempotent (second run produces identical output)"
else
    report 1 "write mode is idempotent"
fi

# --- Summary -----------------------------------------------------------------
echo ""
printf 'Results: %d passed, %d failed\n' "$passed" "$failed"
[ "$failed" -eq 0 ] || exit 1
