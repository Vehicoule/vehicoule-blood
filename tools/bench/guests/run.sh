#!/bin/sh
# macOS only. Matched offline recorded-fixture benchmark: Blood-built vs
# Rust-built Vehicoule Wasm guests on the real wasmi runner.
#
# Uses the existing guest binaries (no guest rebuild, no SDK rebuild) and the
# recorded HTTP fixtures shared by both plugin checkouts. Everything is
# copied into a temporary directory; the shared checkouts are only read.
# No network access: cargo builds offline from the local cache and every
# guest http_request is answered from the recorded exchanges.
#
# Controls:
#   BENCH_RUNS        fresh processes per guest, default 3 (1-10)
#   BENCH_ITERATIONS  calls per operation per process, default 9 (1-256)
#   BENCH_TIMEOUT     seconds bounding each measured process, default 120
#   VEHICOULE_PLUGINS / VEHICOULE_PLUGINS_BLOOD  sibling checkout paths
set -eu

here=$(cd "$(dirname "$0")" && pwd)
repo=$(cd "$here/../../.." && pwd)
[ "$(uname -s)" = Darwin ] || { echo "run.sh requires macOS (/usr/bin/time -l)" >&2; exit 1; }
[ -x /usr/bin/time ] || { echo "run.sh requires /usr/bin/time -l" >&2; exit 1; }
command -v cargo >/dev/null 2>&1 || { echo "run.sh requires cargo" >&2; exit 1; }
command -v python3 >/dev/null 2>&1 || { echo "run.sh requires python3" >&2; exit 1; }
command -v shasum >/dev/null 2>&1 || { echo "run.sh requires shasum" >&2; exit 1; }
timer=$(command -v gtimeout || command -v timeout) || {
    echo "Install timeout or gtimeout" >&2
    exit 1
}

runs=${BENCH_RUNS:-3}
iterations=${BENCH_ITERATIONS:-9}
seconds=${BENCH_TIMEOUT:-120}
case "$runs" in ""|*[!0-9]*|0*) echo "BENCH_RUNS must be a positive integer" >&2; exit 2 ;; esac
case "$iterations" in ""|*[!0-9]*|0*) echo "BENCH_ITERATIONS must be a positive integer" >&2; exit 2 ;; esac
case "$seconds" in ""|*[!0-9]*|0*) echo "BENCH_TIMEOUT must be a positive integer" >&2; exit 2 ;; esac
[ "$runs" -le 10 ] || { echo "BENCH_RUNS must be at most 10" >&2; exit 2; }
[ "$iterations" -le 256 ] || { echo "BENCH_ITERATIONS must be at most 256" >&2; exit 2; }

plugins=${VEHICOULE_PLUGINS:-"$repo/../vehicoule-plugins"}
plugins_blood=${VEHICOULE_PLUGINS_BLOOD:-"$repo/../vehicoule-plugins-blood"}
pin=5e7bdd44eca1660825f5667f61e96e9dc7473852
[ "$(git -C "$plugins" rev-parse HEAD)" = "$pin" ] || {
    echo "Expected vehicoule-plugins at $pin" >&2
    exit 1
}
[ -f "$plugins_blood/plugins/lrclib/lrclib.wasm" ] || {
    echo "Missing Blood lrclib guest at $plugins_blood/plugins/lrclib/lrclib.wasm" >&2
    exit 1
}
[ -f "$plugins_blood/plugins/ytm/ytm.wasm" ] || {
    echo "Missing Blood ytm guest at $plugins_blood/plugins/ytm/ytm.wasm" >&2
    exit 1
}

out=$(mktemp -d)
trap 'rm -rf "$out"' EXIT
mkdir -p "$out/guests" "$out/fixtures" "$out/runner/src"

# Existing guest binaries, copied unmodified (no rebuild).
cp "$plugins/catalog/dist/org.vehicoule.lrclib-0.3.0.wasm" "$out/guests/"
cp "$plugins/catalog/dist/org.vehicoule.ytm-0.4.1.wasm" "$out/guests/"
cp "$plugins_blood/plugins/lrclib/lrclib.wasm" "$out/guests/"
cp "$plugins_blood/plugins/ytm/ytm.wasm" "$out/guests/"

# Recorded fixtures from the pinned reference checkout.
cp "$plugins/conformance/fixtures/lrclib/recorded.json" "$out/fixtures/lrclib-recorded.json"
cp "$plugins/conformance/fixtures/ytm/recorded.json" "$out/fixtures/ytm-recorded.json"

# The matched workload requires both checkouts to carry identical fixtures.
cmp -s "$plugins/conformance/fixtures/lrclib/recorded.json" \
    "$plugins_blood/conformance/fixtures/lrclib/recorded.json" || {
    echo "lrclib recorded fixtures differ between the two checkouts" >&2
    exit 1
}
cmp -s "$plugins/conformance/fixtures/ytm/recorded.json" \
    "$plugins_blood/conformance/fixtures/ytm/recorded.json" || {
    echo "ytm recorded fixtures differ between the two checkouts" >&2
    exit 1
}
echo "fixtures: identical in both checkouts (lrclib, ytm recorded.json)"

# Verify the signed Rust guests against the pinned catalog index.
python3 - "$plugins/catalog/index.json" "$out/guests" <<'EOF'
import hashlib, json, sys
index = json.load(open(sys.argv[1]))
guests_dir = sys.argv[2]
for entry in index["signed"]["plugins"]:
    path = f"{guests_dir}/{entry['id']}-{entry['version']}.wasm"
    data = open(path, "rb").read()
    digest = hashlib.sha256(data).hexdigest()
    assert len(data) == entry["size"], f"{entry['id']}: size mismatch"
    assert digest == entry["sha256"], f"{entry['id']}: sha256 mismatch"
    print(f"catalog: verified {entry['id']} {entry['version']}: {len(data)} bytes, sha256 {digest[:16]}… ok")
EOF

for f in "$out/guests"/*.wasm; do
    echo "guest: $(basename "$f") $(stat -f %z "$f") bytes sha256 $(shasum -a 256 "$f" | awk '{print $1}')"
done

# Spec and runner sources; offline release build with the pinned lockfile.
cp "$here/workload.json" "$out/workload.json"
cp "$here/runner/Cargo.toml" "$here/runner/Cargo.lock" "$out/runner/"
cp "$here/runner/src/main.rs" "$out/runner/src/"
export CARGO_NET_OFFLINE=true CARGO_TARGET_DIR="$out/target"
"$timer" -k 5 "$seconds" cargo build --release --locked --offline --quiet \
    --manifest-path "$out/runner/Cargo.toml"
bench="$CARGO_TARGET_DIR/release/vehicoule-guest-bench"
[ -x "$bench" ] || { echo "built runner missing at $bench" >&2; exit 1; }

labels="rust-lrclib-0.3.0 blood-lrclib-0.3.1 rust-ytm-0.4.1 blood-ytm-0.5.0"
reports=""
rss_args=""
for label in $labels; do
    rss_max=0
    run=1
    while [ "$run" -le "$runs" ]; do
        report="$out/report-$label-$run.json"
        tf="$out/time-$label-$run.txt"
        /usr/bin/time -l -o "$tf" "$timer" -k 5 "$seconds" \
            "$bench" run --spec "$out/workload.json" --guest "$label" \
            --iterations "$iterations" --out "$report"
        rss=$(awk '/maximum resident set size/ { print $1; exit }' "$tf")
        [ -n "$rss" ] || { echo "could not read peak RSS for $label run $run" >&2; exit 1; }
        if [ "$rss" -gt "$rss_max" ]; then rss_max=$rss; fi
        reports="$reports $report"
        run=$((run + 1))
    done
    rss_args="$rss_args --rss $label=$rss_max"
done

code=0
# shellcheck disable=SC2086
"$bench" merge --out "$out/final.json" $rss_args $reports || code=$?

if [ "$code" -ne 0 ]; then
    trap - EXIT
    echo "benchmark artifacts kept in $out (merge exit $code)" >&2
    exit "$code"
fi
echo "PASS: matched benchmark completed; all operations validated on every guest"
