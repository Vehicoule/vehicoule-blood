#!/bin/sh
# Blood SDK startup/size benchmark orchestrator (macOS, offline).
#
# Copies the current sdk/dist/macos artifacts to an isolated temporary
# directory, then measures cold open+attach and restored-queue startup across
# fresh processes. Each iteration runs tools/bench/startup/bench.dart under
# /usr/bin/time -l for peak RSS. Reports median/p95 wall time and peak RSS.
#
# Usage:
#   sh tools/bench/startup/run.sh [--runs N] [--queue-size N] [--keep]
#
#   --runs N        Iterations per scenario (1..20, default 7).
#   --queue-size N  Tracks added to the restore checkpoint via
#                   queue.enqueue_many (1..512, default 50). The default
#                   persistent-open fixture already seeds 3 entries
#                   [42, 43, 42], so the restored queue holds N+3 entries.
#   --keep          Keep the temporary directory for inspection.
#
# Requires: macOS, Dart ($HOME/.local/flutter/bin/dart or on PATH),
# /usr/bin/time. No network, no SDK rebuild. All writes stay in a temp dir.
set -eu

fail() {
    echo "error: $*" >&2
    exit 1
}

[ "$(uname -s)" = Darwin ] || fail "requires macOS"

script_dir=$(cd "$(dirname "$0")" && pwd)
repo=$(cd "$script_dir/../../.." && pwd)

if [ -n "${DART:-}" ]; then
    :
elif command -v dart >/dev/null 2>&1; then
    DART=$(command -v dart)
elif [ -x "$HOME/.local/flutter/bin/dart" ]; then
    DART="$HOME/.local/flutter/bin/dart"
else
    fail "dart not found (set DART or install Flutter)"
fi

runs=7
queue_size=50
keep=0
while [ $# -gt 0 ]; do
    case "$1" in
        --runs) runs=$2; shift 2 ;;
        --runs=*) runs=${1#--runs=}; shift ;;
        --queue-size) queue_size=$2; shift 2 ;;
        --queue-size=*) queue_size=${1#--queue-size=}; shift ;;
        --keep) keep=1; shift ;;
        *) fail "unknown argument: $1" ;;
    esac
done

case "$runs" in ''|*[!0-9]*) fail "--runs must be an integer" ;; esac
[ "$runs" -ge 1 ] && [ "$runs" -le 20 ] || fail "--runs must be 1..20"
case "$queue_size" in ''|*[!0-9]*) fail "--queue-size must be an integer" ;; esac
[ "$queue_size" -ge 1 ] && [ "$queue_size" -le 512 ] || fail "--queue-size must be 1..512"

dist="$repo/sdk/dist/macos"
[ -d "$dist" ] || fail "SDK artifacts not found at $dist (run sh sdk/build.sh macos first)"
for lib in libvehicoule_blood.dylib libvehicoule_owner.dylib; do
    [ -s "$dist/$lib" ] || fail "missing $dist/$lib"
done

tmp=$(mktemp -d /tmp/vehicoule-startup-bench.XXXXXX)
cleanup() {
    if [ "$keep" = "1" ]; then
        echo "kept: $tmp" >&2
    else
        rm -rf "$tmp"
    fi
}
trap cleanup EXIT

mkdir -p "$tmp/libs" "$tmp/data" "$tmp/samples"

# Capture original artifact sizes before any modification.
blood_bytes=$(stat -f %z "$dist/libvehicoule_blood.dylib")
owner_bytes=$(stat -f %z "$dist/libvehicoule_owner.dylib")
providers_bytes=0
if [ -s "$dist/libvehicoule_providers.dylib" ]; then
    providers_bytes=$(stat -f %z "$dist/libvehicoule_providers.dylib")
fi

cp "$dist/libvehicoule_blood.dylib" "$dist/libvehicoule_owner.dylib" "$tmp/libs/"
if [ -s "$dist/libvehicoule_providers.dylib" ]; then
    cp "$dist/libvehicoule_providers.dylib" "$tmp/libs/"
fi

for lib in "$tmp/libs/"*.dylib; do
    codesign --verify --strict "$lib" || fail "Rebuild the SDK with sh sdk/build.sh macos"
done

owner_lib="$tmp/libs/libvehicoule_owner.dylib"

# Run one worker iteration under /usr/bin/time -l.
# Usage: run_iteration <scenario> <tag> [worker args...]
# Appends one JSON sample line to $tmp/samples/<scenario>.jsonl.
run_iteration() {
    scenario=$1
    tag=$2
    shift 2
    out="$tmp/samples/$scenario.$tag.out.json"
    terr="$tmp/samples/$scenario.$tag.time.txt"
    serr="$tmp/samples/$scenario.$tag.stderr.txt"
    if ! /usr/bin/time -l -o "$terr" "$DART" "$script_dir/bench.dart" "$@" \
        > "$out" 2>"$serr"; then
        echo "iteration failed ($scenario/$tag):" >&2
        cat "$serr" >&2
        return 1
    fi
    real_s=$(awk '/real/ {print $1}' "$terr")
    rss_b=$(awk '/maximum resident set size/ {print $1}' "$terr")
    wall_ms=$(awk -v s="$real_s" 'BEGIN {printf "%.3f", s * 1000}')
    # Merge worker JSON with wall/RSS using a one-liner JSON rewrite.
    worker_json=$(cat "$out")
    merged=$(WORKER_JSON="$worker_json" WALL_MS="$wall_ms" RSS_B="$rss_b" \
        "$DART" "$script_dir/merge.dart")
    echo "$merged" >> "$tmp/samples/$scenario.jsonl"
}

# --- Seed the restore checkpoint (not timed for reporting) ---
seed_checkpoint="$tmp/data/restore-checkpoint.db"
run_iteration seed seed \
    --owner-lib="$owner_lib" \
    --checkpoint="$seed_checkpoint" \
    --session=9001 \
    --mode=seed \
    --queue-size="$queue_size" || fail "seed failed"
expected_queue=$((queue_size + 3))
seed_checkpoint_bytes=$(stat -f %z "$seed_checkpoint")

# --- Cold open+attach iterations (fresh checkpoint each time) ---
i=0
while [ "$i" -lt "$runs" ]; do
    i=$((i + 1))
    run_iteration cold "iter$i" \
        --owner-lib="$owner_lib" \
        --checkpoint="$tmp/data/cold-$i.db" \
        --session=$((9100 + i)) \
        --mode=cold || fail "cold iteration $i failed"
done

# --- Restored queue iterations (same seeded checkpoint) ---
i=0
while [ "$i" -lt "$runs" ]; do
    i=$((i + 1))
    run_iteration restore "iter$i" \
        --owner-lib="$owner_lib" \
        --checkpoint="$seed_checkpoint" \
        --session=$((9200 + i)) \
        --mode=restore \
        --expect-queue="$expected_queue" || fail "restore iteration $i failed"
done

# --- Compute and report stats ---
"$DART" "$script_dir/report.dart" \
    --samples-dir="$tmp/samples" \
    --runs="$runs" \
    --blood-bytes="$blood_bytes" \
    --owner-bytes="$owner_bytes" \
    --providers-bytes="$providers_bytes" \
    --seed-checkpoint-bytes="$seed_checkpoint_bytes" \
    --expected-queue="$expected_queue"
