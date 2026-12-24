#!/bin/sh
# Matched offline queue command benchmark: Blood wire bridge vs Rust coordinator.
#
# Builds the Rust driver (cargo, offline, jobs 2, isolated target dir) and the
# Blood bridge cdylib (source build from probes/bridge into the temp dir, or a
# caller-supplied prebuilt dylib via --dylib), then runs both sides through the
# same deterministic queue operation sequence at each size with warmup runs,
# repeated measured runs, per-run wall time and peak RSS (/usr/bin/time -l),
# and cross-side output verification (identical order checksums).
#
# All temporary artifacts (cargo target, dylib copy, results) live in one
# mktemp directory that is removed on exit unless --keep is passed. The shared
# checkouts are only read, except for the content-addressed .blood build cache
# that any blood build updates.
#
# Usage:
#   sh tools/bench/queue/run.sh [--runs N] [--warmups N] [--sizes "100 1000 10000"]
#                               [--moves K] [--cycles C] [--dylib PATH] [--keep]
#
#   --runs N      measured runs per side and size (1..20, default 7)
#   --warmups N   discarded warmup runs per side and size (0..10, default 2)
#   --sizes LIST  queue sizes (default "100 1000 10000")
#   --moves K     move-phase commands per run (default 100)
#   --cycles C    shuffle and repeat cycles per run (default 10)
#   --dylib PATH  use a prebuilt bridge cdylib instead of a source build
#                 (the copy is re-signed ad-hoc: this managed Mac SIGKILLs
#                 processes that load a dylib whose signature was invalidated)
#   --keep        keep the temporary directory and print its path
#
# Requires: macOS, /usr/bin/time -l, python3, cargo, the pinned Blood toolchain.
# No network: cargo builds offline from the local cache (Cargo.lock is pinned)
# and blood runs with BLOOD_OFFLINE=1.
set -eu

fail() {
    echo "error: $*" >&2
    exit 1
}

[ "$(uname -s)" = Darwin ] || fail "requires macOS (/usr/bin/time -l)"
[ -x /usr/bin/time ] || fail "requires /usr/bin/time -l"
command -v python3 >/dev/null 2>&1 || fail "requires python3"
command -v cargo >/dev/null 2>&1 || fail "requires cargo"

script_dir=$(cd "$(dirname "$0")" && pwd)
repo=$(cd "$script_dir/../../.." && pwd)
rust_dir="$script_dir/rust"

runs=7
warmups=2
sizes="100 1000 10000"
moves=100
cycles=10
dylib_arg=""
keep=0
while [ $# -gt 0 ]; do
    case "$1" in
        --runs) runs=$2; shift 2 ;;
        --runs=*) runs=${1#--runs=}; shift ;;
        --warmups) warmups=$2; shift 2 ;;
        --warmups=*) warmups=${1#--warmups=}; shift ;;
        --sizes) sizes=$2; shift 2 ;;
        --sizes=*) sizes=${1#--sizes=}; shift ;;
        --moves) moves=$2; shift 2 ;;
        --moves=*) moves=${1#--moves=}; shift ;;
        --cycles) cycles=$2; shift 2 ;;
        --cycles=*) cycles=${1#--cycles=}; shift ;;
        --dylib) dylib_arg=$2; shift 2 ;;
        --dylib=*) dylib_arg=${1#--dylib=}; shift ;;
        --keep) keep=1; shift ;;
        *) fail "unknown argument: $1" ;;
    esac
done
case "$runs" in ''|*[!0-9]*) fail "--runs must be an integer" ;; esac
[ "$runs" -ge 1 ] && [ "$runs" -le 20 ] || fail "--runs must be 1..20"
case "$warmups" in ''|*[!0-9]*) fail "--warmups must be an integer" ;; esac
[ "$warmups" -le 10 ] || fail "--warmups must be 0..10"
[ -f "$rust_dir/Cargo.toml" ] || fail "missing $rust_dir/Cargo.toml"
[ -f "$rust_dir/Cargo.lock" ] || fail "missing $rust_dir/Cargo.lock (pin it with cargo generate-lockfile --offline)"

tmp=$(mktemp -d "${TMPDIR:-/tmp}/queuebench.XXXXXX") || fail "mktemp failed"
cleanup() {
    if [ "$keep" = 1 ]; then
        echo "kept temporary directory: $tmp"
    else
        rm -rf "$tmp"
    fi
}
trap cleanup EXIT

# Pinned Blood toolchain, same selection as the dev launcher.
version=$(sed -n 's/.*toolchain: "\([^"]*\)".*/\1/p' "$repo/workspace.blood" | head -1)
[ -n "$version" ] || fail "no toolchain pin in workspace.blood"
compiler="$HOME/.blood/toolchains/v$version"
[ -x "$compiler/blood" ] || fail "missing Blood toolchain $version at $compiler"
PATH="$compiler:$PATH"
export PATH BLOOD_OFFLINE=1
export CARGO_NET_OFFLINE=true CARGO_BUILD_JOBS=2
export CARGO_TARGET_DIR="$tmp/cargo-target"

echo "== building Rust driver (offline, jobs 2, isolated target) =="
cargo build --release --offline --locked --manifest-path "$rust_dir/Cargo.toml" \
    >"$tmp/cargo-build.log" 2>&1 || {
    tail -20 "$tmp/cargo-build.log" >&2
    fail "cargo build failed (see $tmp/cargo-build.log)"
}
bin="$CARGO_TARGET_DIR/release/queuebench"
[ -x "$bin" ] || fail "driver binary missing at $bin"

if [ -n "$dylib_arg" ]; then
    echo "== using prebuilt Blood bridge dylib: $dylib_arg =="
    [ -f "$dylib_arg" ] || fail "dylib not found: $dylib_arg"
    cp "$dylib_arg" "$tmp/libvehicoule_blood.dylib"
    # Re-sign the copy ad-hoc: a shared copy whose signature was invalidated
    # after signing makes macOS SIGKILL any process that loads it.
    codesign --force --sign - "$tmp/libvehicoule_blood.dylib" >/dev/null 2>&1 \
        || fail "codesign failed on the dylib copy"
else
    echo "== building Blood bridge cdylib from probes/bridge (offline) =="
    (cd "$repo/probes/bridge" && blood build bridgeprobe.open_session \
        --emit cdylib --emit-header "$tmp/probe.h" \
        -o "$tmp/libvehicoule_blood.dylib") >"$tmp/blood-build.log" 2>&1 || {
        tail -20 "$tmp/blood-build.log" >&2
        fail "blood build failed (shared checkout may carry in-progress edits); see $tmp/blood-build.log or pass --dylib PATH"
    }
fi
dylib="$tmp/libvehicoule_blood.dylib"
[ -f "$dylib" ] || fail "dylib missing at $dylib"

results="$tmp/results.tsv"
: >"$results"

run_one() {
    # side size run_index out_label record(0/1)
    side=$1 size=$2 idx=$3 label=$4 record=$5
    if [ "$side" = blood ]; then
        set -- "$bin" blood --dylib "$dylib" --size "$size" --moves "$moves" --cycles "$cycles"
    else
        set -- "$bin" rust --size "$size" --moves "$moves" --cycles "$cycles"
    fi
    out="$tmp/out-${label}.json"
    terr="$tmp/time-${label}.txt"
    start_ns=$(date +%s%N)
    if ! /usr/bin/time -l -o "$terr" "$@" >"$out" 2>"$tmp/err-${label}.txt"; then
        echo "run failed: side=$side size=$size idx=$idx" >&2
        cat "$tmp/err-${label}.txt" >&2
        return 1
    fi
    end_ns=$(date +%s%N)
    if [ "$record" = 1 ]; then
        # Wall includes the /usr/bin/time wrapper overhead (~1 ms); RSS comes
        # from time -l. macOS time prints real time only at centisecond
        # precision, too coarse for these runs, hence the date measurement.
        wall=$(python3 -c "print(f'{($end_ns - $start_ns) / 1e9:.6f}')")
        rss=$(awk '/maximum resident set size/ {print $1; exit}' "$terr")
        printf '%s\t%s\t%s\t%s\t%s\t%s\n' "$side" "$size" "$idx" "$wall" "$rss" "$out" >>"$results"
    fi
}

for size in $sizes; do
    for side in blood rust; do
        w=0
        while [ "$w" -lt "$warmups" ]; do
            w=$((w + 1))
            echo "warmup: side=$side size=$size run=$w"
            run_one "$side" "$size" "warmup$w" "warmup-${side}-${size}-${w}" 0 >/dev/null
        done
        r=0
        while [ "$r" -lt "$runs" ]; do
            r=$((r + 1))
            echo "measure: side=$side size=$size run=$r/$runs"
            run_one "$side" "$size" "$r" "run-${side}-${size}-${r}" 1
        done
    done
done

echo "== aggregating =="
python3 - "$results" "$tmp" "$runs" <<'PY'
import json
import statistics
import sys

results_path, tmp, runs = sys.argv[1], sys.argv[2], int(sys.argv[3])

rows = []
with open(results_path) as fh:
    for line in fh:
        side, size, idx, wall, rss, out = line.rstrip("\n").split("\t")
        with open(out) as jf:
            report = json.load(jf)
        rows.append({
            "side": side, "size": int(size), "run": int(idx),
            "wall_s": float(wall), "rss_bytes": int(rss), "report": report,
        })

def pct(sorted_vals, p):
    if not sorted_vals:
        return 0.0
    rank = max(1, int(-(-p * len(sorted_vals) // 1)))
    return sorted_vals[min(rank, len(sorted_vals)) - 1]

def med(vals):
    return statistics.median(vals) if vals else 0.0

PHASES = ["build", "remove", "move", "shuffle_on", "shuffle_off",
          "repeat_all", "repeat_off", "read"]

summary = {}
failures = []
for side in ("blood", "rust"):
    for size in sorted({r["size"] for r in rows if r["side"] == side}):
        runs_rows = [r for r in rows if r["side"] == side and r["size"] == size]
        entry = {"runs": len(runs_rows)}
        walls = sorted(r["wall_s"] for r in runs_rows)
        entry["process_wall_s"] = {"median": med(walls), "p95": pct(walls, 0.95),
                                    "min": walls[0], "max": walls[-1]}
        rss = sorted(r["rss_bytes"] for r in runs_rows)
        entry["peak_rss_bytes"] = {"median": med(rss), "max": rss[-1]}
        phases = {}
        for phase in PHASES:
            walls_p = sorted(r["report"]["phases"][phase]["wall_us"] for r in runs_rows)
            meds_p = sorted(r["report"]["phases"][phase]["median_us"] for r in runs_rows)
            p95s_p = sorted(r["report"]["phases"][phase]["p95_us"] for r in runs_rows)
            phases[phase] = {
                "wall_us_median": med(walls_p), "wall_us_p95": pct(walls_p, 0.95),
                "cmd_median_us_median": med(meds_p), "cmd_median_us_p95": pct(meds_p, 0.95),
                "cmd_p95_us_median": med(p95s_p),
                "n_commands": runs_rows[0]["report"]["phases"][phase]["n"],
            }
        entry["phases"] = phases
        reads = [r["report"]["read"] for r in runs_rows]
        entry["read"] = {
            "count": reads[0]["count"],
            "checksum": reads[0]["checksum"],
            "verify_all_ok": all(r["verify"] == "ok" for r in reads),
            "checksums_all_equal": len({r["checksum"] for r in reads}) == 1,
        }
        if not entry["read"]["verify_all_ok"]:
            failures.append(f"{side} size={size}: verification failed in some run")
        if not entry["read"]["checksums_all_equal"]:
            failures.append(f"{side} size={size}: checksum differs across runs")
        summary[f"{side}:{size}"] = entry

# Cross-side output verification: identical order checksums and counts.
for size in sorted({r["size"] for r in rows}):
    b = summary.get(f"blood:{size}")
    r = summary.get(f"rust:{size}")
    if not b or not r:
        failures.append(f"size={size}: missing side")
        continue
    if b["read"]["checksum"] != r["read"]["checksum"]:
        failures.append(
            f"size={size}: checksum mismatch blood={b['read']['checksum']} rust={r['read']['checksum']}")
    if b["read"]["count"] != r["read"]["count"]:
        failures.append(f"size={size}: count mismatch")

with open(f"{tmp}/report.json", "w") as fh:
    json.dump({"summary": summary, "failures": failures}, fh, indent=1)

print("")
print("per-run process wall (s) and peak RSS (MiB), medians over runs:")
print(f"{'side':6} {'size':>6} {'runs':>4} {'wall med':>9} {'wall p95':>9} {'rss med':>9} {'rss max':>9}")
for key in sorted(summary):
    e = summary[key]
    side, size = key.split(":")
    w = e["process_wall_s"]
    rss = e["peak_rss_bytes"]
    print(f"{side:6} {size:>6} {e['runs']:>4} {w['median']:9.3f} {w['p95']:9.3f} "
          f"{rss['median']/1048576:9.1f} {rss['max']/1048576:9.1f}")

print("")
print("phase wall time us (median / p95 across runs) and command latency us (median of per-run medians):")
print(f"{'side':6} {'size':>6} {'phase':12} {'n':>6} {'wall med':>10} {'wall p95':>10} {'cmd med':>9} {'cmd p95':>9}")
for key in sorted(summary):
    e = summary[key]
    side, size = key.split(":")
    for phase in PHASES:
        p = e["phases"][phase]
        print(f"{side:6} {size:>6} {phase:12} {p['n_commands']:>6} "
              f"{p['wall_us_median']:10.1f} {p['wall_us_p95']:10.1f} "
              f"{p['cmd_median_us_median']:9.1f} {p['cmd_p95_us_median']:9.1f}")

print("")
print("output verification (order checksum must match across sides):")
for size in sorted({r["size"] for r in rows}):
    b = summary.get(f"blood:{size}")
    r = summary.get(f"rust:{size}")
    if b and r:
        match = "MATCH" if b["read"]["checksum"] == r["read"]["checksum"] else "MISMATCH"
        print(f"size={size}: blood={b['read']['checksum']} rust={r['read']['checksum']} "
              f"count={b['read']['count']}/{r['read']['count']} {match}")

if failures:
    print("")
    for f in failures:
        print(f"FAILURE: {f}")
    sys.exit(1)
print("")
print("all verifications passed")
print(f"full report: {tmp}/report.json")
PY
