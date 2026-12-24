#!/bin/sh
# sdk/acceptance.sh - fail-closed macOS acceptance for the offline local SDK.
#
# Builds the SDK via sdk/build.sh macos, verifies the three dylibs are present,
# then runs the real sibling Flutter integration tests:
#   - test/blood_native_clean_test.dart        (native clean-room suite)
#   - test/blood_host_test.dart                (Native Blood FFI + Provider Wasm group)
#
# Fails closed: any missing library, skipped test, or zero-test run is an error.
# No network. Bounded waits. Cleanup on exit.
#
# Usage:
#   sh sdk/acceptance.sh
#
# Environment:
#   VEHICOULE_FLUTTER   Path to sibling Flutter app
#                       (default: ../vehicoule/apps/flutter relative to repo root)
#   ACCEPTANCE_TIMEOUT  Per-suite timeout in seconds (default: 600)

set -eu

fail() {
    echo "error: $*" >&2
    exit 1
}

# --- Platform -----------------------------------------------------------------
[ "$(uname -s)" = "Darwin" ] || fail "acceptance requires macOS"

# --- Paths --------------------------------------------------------------------
sdk_dir=$(cd "$(dirname "$0")" && pwd)
repo=$(cd "$sdk_dir/.." && pwd)
flutter_dir=${VEHICOULE_FLUTTER:-"$repo/../vehicoule/apps/flutter"}
dist_macos="$sdk_dir/dist/macos"
timeout_seconds=${ACCEPTANCE_TIMEOUT:-600}
case "$timeout_seconds" in
    ""|*[!0-9]*|0*) fail "ACCEPTANCE_TIMEOUT must be a positive integer" ;;
esac

# --- Toolchain ----------------------------------------------------------------
if ! command -v flutter >/dev/null 2>&1 && [ -x "$HOME/.local/flutter/bin/flutter" ]; then
    PATH="$HOME/.local/flutter/bin:$PATH"
    export PATH
fi
command -v flutter >/dev/null 2>&1 || fail "flutter not found on PATH"

timer=$(command -v gtimeout || command -v timeout) ||
    fail "Install gtimeout or timeout for bounded waits"

echo "==> Checking SDK and Flutter adapter parity"
sh "$sdk_dir/check_bridge_sync.sh" --flutter "$flutter_dir"

# --- Step 1: Build offline local SDK ------------------------------------------
echo "==> Building offline local SDK (sdk/build.sh macos)"
VCP_LIVE=0 VCP_BLOOD_PLUGINS=0 "$timer" -k 5 "$timeout_seconds" sh "$sdk_dir/build.sh" macos

# --- Step 2: Verify libraries present -----------------------------------------
echo "==> Verifying SDK libraries in $dist_macos"
for lib in libvehicoule_blood.dylib libvehicoule_owner.dylib libvehicoule_providers.dylib; do
    path="$dist_macos/$lib"
    [ -f "$path" ] || fail "missing SDK library: $path"
    [ -s "$path" ] || fail "empty SDK library: $path"
    codesign --verify --strict "$path"
    echo "    ok: $lib"
done

# Load the actual distribution before Flutter tests stage their own copies.
"$timer" -k 5 "$timeout_seconds" dart "$sdk_dir/vehicoule_blood_sdk_validation_test.dart" \
    "$dist_macos/libvehicoule_owner.dylib"

"$timer" -k 5 "$timeout_seconds" dart "$sdk_dir/paging_native_test.dart" "$dist_macos/libvehicoule_owner.dylib"

# --- Step 3: Verify Flutter app -----------------------------------------------
[ -d "$flutter_dir" ] || fail "Flutter app not found at $flutter_dir (set VEHICOULE_FLUTTER)"
[ -f "$flutter_dir/pubspec.yaml" ] || fail "not a Flutter package: $flutter_dir"

# --- Step 4: Run Flutter tests ------------------------------------------------
# REQUIRE_BLOOD_SDK=1 signals the native integration tests to fail (not skip)
# when dylibs are missing, so a broken build cannot silently pass.
export REQUIRE_BLOOD_SDK=1

out_file=""
cleanup() {
    if [ -n "$out_file" ]; then rm -f "$out_file"; fi
}
trap cleanup EXIT

# run_suite DESCRIPTION [flutter-test-args...]
# Runs flutter test --no-pub with a bounded wait, then fails closed on:
#   - non-zero exit status (including timeout)
#   - any skipped test (~N: marker in the expanded reporter progress line)
#   - zero tests ran (summary line shows +0)
run_suite() {
    desc=$1
    shift
    echo "==> $desc"
    out_file=$(mktemp)

    set +e
    ( cd "$flutter_dir" && "$timer" -k 5 "$timeout_seconds" \
        flutter test --no-pub --reporter expanded "$@" ) >"$out_file" 2>&1
    status=$?
    set -e

    cat "$out_file"

    # Check timeout first (124 = timeout(1), 137 = 128+SIGKILL).
    if [ "$status" -eq 124 ] || [ "$status" -eq 137 ]; then
        fail "$desc: timed out after ${timeout_seconds}s"
    fi
    [ "$status" -eq 0 ] || fail "$desc: flutter test exited $status"

    # Fail on any skip: the expanded reporter marks skip counts as ~N: in the
    # progress line (e.g. "00:01 +0 ~1: All tests passed!").
    if grep -qE '~[0-9]+:' "$out_file"; then
        fail "$desc: skipped tests detected (fail-closed on skip)"
    fi

    # Fail on zero tests: extract the passed count from the summary line.
    summary=$(grep -E 'All tests passed!|Some tests failed\.' "$out_file" | tail -1)
    [ -n "$summary" ] || fail "$desc: no test summary found in output"
    passed=$(echo "$summary" | sed -E 's/.*\+([0-9]+).*/\1/')
    case "$passed" in
        ""|*[!0-9]*) fail "$desc: could not parse passed count from: $summary" ;;
    esac
    [ "$passed" -gt 0 ] || fail "$desc: zero tests ran"

    echo "    ok: $passed test(s) passed, 0 skipped"
    rm -f "$out_file"
    out_file=""
}

# 4a: Native clean-room suite.
clean_test="$flutter_dir/test/blood_native_clean_test.dart"
[ -f "$clean_test" ] ||
    fail "missing test file: $clean_test"
run_suite "blood_native_clean_test.dart" "test/blood_native_clean_test.dart"

# 4b: Native Blood FFI + Provider Wasm integration group in blood_host_test.dart.
host_test="$flutter_dir/test/blood_host_test.dart"
[ -f "$host_test" ] || fail "missing test file: $host_test"
run_suite "blood_host_test.dart: Native Blood FFI + Provider Wasm integration" \
    --plain-name "Native Blood FFI + Provider Wasm integration" \
    "test/blood_host_test.dart"

echo ""
echo "ACCEPTANCE PASSED"
