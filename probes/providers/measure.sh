#!/bin/sh
# macOS only. Measure the signed runtime C ABI probe over fixture calls with
# a temporary driver: cold vs steady process, per-call fresh runtime startup,
# peak RSS and dylib bytes. Mirrors the host.sh isolated build through
# pinned.sh without changing host.sh or its default invocation. Offline only.
# Reports observations, not production conclusions or performance targets.
set -eu

here=$(cd "$(dirname "$0")" && pwd)
[ "$(uname -s)" = Darwin ] || { echo "measure.sh requires macOS" >&2; exit 1; }
[ -x /usr/bin/time ] || { echo "measure.sh requires /usr/bin/time -l" >&2; exit 1; }
command -v cc >/dev/null 2>&1 || { echo "measure.sh requires a C compiler (cc)" >&2; exit 1; }

profile=${MEASURE_PROFILE:-release}
case "$profile" in
    release) cargo_profile=release ;;
    debug) cargo_profile=dev ;;
    *) echo "MEASURE_PROFILE must be release or debug" >&2; exit 2 ;;
esac
runs=${MEASURE_RUNS:-3}
iterations=${MEASURE_ITERATIONS:-5}
measure_seconds=${MEASURE_TIMEOUT:-120}
case "$runs" in ""|*[!0-9]*|0*) echo "MEASURE_RUNS must be a positive integer" >&2; exit 2 ;; esac
case "$iterations" in ""|*[!0-9]*|0*) echo "MEASURE_ITERATIONS must be a positive integer" >&2; exit 2 ;; esac
case "$measure_seconds" in ""|*[!0-9]*|0*) echo "MEASURE_TIMEOUT must be a positive integer" >&2; exit 2 ;; esac
[ "$runs" -le 10 ] || { echo "MEASURE_RUNS must be at most 10" >&2; exit 2; }
[ "$iterations" -le 64 ] || { echo "MEASURE_ITERATIONS must be at most 64" >&2; exit 2; }

reference="$here/../../../vehicoule"
pin=fdbb0820e47b6c6c59d0eca2e90a6a992217fe4e
[ "$(git -C "$reference" rev-parse HEAD)" = "$pin" ] || { echo "Expected vehicoule at $pin" >&2; exit 1; }

. "$here/pinned.sh"

# Isolated build, identical to host.sh: archived pins only, offline cargo.
# The Blood caller build is intentionally skipped: this script measures the
# C ABI dylib through a temporary driver and never touches the Blood store.
root="$out/experiment"
host="$root/blood/probes/providers/host"
mkdir -p "$root/vehicoule" "$root/vehicoule-plugins" "$host/src"
tar -xf "$out/plugins.tar" -C "$root/vehicoule-plugins"
git -C "$reference" archive -o "$out/runtime.tar" "$pin" Cargo.toml crates
tar -xf "$out/runtime.tar" -C "$root/vehicoule"
cp "$here/host/Cargo.toml" "$here/host/Cargo.lock" "$host/"
cp "$here/host/src/lib.rs" "$host/src/"
"$timer" -k 5 "$seconds" cargo build --profile "$cargo_profile" --manifest-path "$host/Cargo.toml" --locked --offline --quiet
dylib="$CARGO_TARGET_DIR/$profile/libprovider_host_probe.dylib"
[ -f "$dylib" ] || { echo "built dylib missing at $dylib" >&2; exit 1; }
dylib_bytes=$(stat -f %z "$dylib")

# Temporary driver: dlopen the pinned dylib and time fixture_invoke calls.
cat > "$out/driver.c" <<'EOF'
/* Temporary measurement driver for the signed runtime C ABI probe.
 * Generated and compiled by measure.sh inside its temporary directory.
 * Usage:
 *   driver self-test DYLD
 *   driver measure DYLD ITERATIONS CMD[=EXPECT]...
 * EXPECT is "ok" (positive return, byte-identical replies) or an exact
 * negative code. Prints TSV records on stdout, diagnostics on stderr. */
#include <dlfcn.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>

#define CAP 1048576u

typedef int64_t (*invoke_fn)(const uint8_t *, uint64_t, uint8_t *, uint64_t);

static double now_ms(void) {
    struct timespec ts;
    if (clock_gettime(CLOCK_MONOTONIC, &ts) != 0) {
        perror("clock_gettime");
        exit(2);
    }
    return (double)ts.tv_sec * 1000.0 + (double)ts.tv_nsec / 1000000.0;
}

static invoke_fn load(const char *path) {
    double start = now_ms();
    void *lib = dlopen(path, RTLD_LOCAL | RTLD_NOW);
    if (!lib) {
        fprintf(stderr, "dlopen %s: %s\n", path, dlerror());
        exit(3);
    }
    invoke_fn invoke = (invoke_fn)dlsym(lib, "fixture_invoke");
    if (!invoke) {
        fprintf(stderr, "dlsym fixture_invoke: %s\n", dlerror());
        exit(4);
    }
    printf("dlopen\t%.3f\n", now_ms() - start);
    return invoke;
}

static int self_test(invoke_fn invoke) {
    uint8_t *out = malloc(CAP);
    if (!out) {
        fprintf(stderr, "self-test: out of memory\n");
        return 2;
    }
    int failures = 0;
    memset(out, 0xCD, 8);
    int64_t n = invoke((const uint8_t *)"lyrics", 6, out, 8);
    if (n != -2) {
        fprintf(stderr, "self-test: short buffer returned %lld, want -2\n", (long long)n);
        failures++;
    }
    for (int i = 0; i < 8; i++) {
        if (out[i] != 0xCD) {
            fprintf(stderr, "self-test: short buffer changed byte %d\n", i);
            failures++;
            break;
        }
    }
    if (invoke((const uint8_t *)"lyrics", 0, out, CAP) != -1) {
        fprintf(stderr, "self-test: zero length not refused\n");
        failures++;
    }
    if (invoke(NULL, 6, out, CAP) != -1) {
        fprintf(stderr, "self-test: null input not refused\n");
        failures++;
    }
    if (invoke((const uint8_t *)"lyrics", 6, NULL, CAP) != -1) {
        fprintf(stderr, "self-test: null output not refused\n");
        failures++;
    }
    if (invoke((const uint8_t *)"lyrics", 6, out, CAP + 1) != -1) {
        fprintf(stderr, "self-test: over-cap capacity not refused\n");
        failures++;
    }
    n = invoke((const uint8_t *)"startup", 7, out, CAP);
    if (n != -3) {
        fprintf(stderr, "self-test: unrecorded operation returned %lld, want -3\n", (long long)n);
        failures++;
    }
    free(out);
    if (failures) return 1;
    printf("self-test\tok\n");
    return 0;
}

static int measure(invoke_fn invoke, long iterations, int count, char **specs) {
    uint8_t *out = malloc(CAP);
    uint8_t *first = malloc(CAP);
    if (!out || !first) {
        fprintf(stderr, "measure: out of memory\n");
        return 2;
    }
    for (int c = 0; c < count; c++) {
        char *spec = specs[c];
        char *eq = strrchr(spec, '=');
        int expect_ok = 1;
        int64_t expect_code = 0;
        if (eq) {
            *eq = '\0';
            if (strcmp(eq + 1, "ok") != 0) {
                expect_ok = 0;
                expect_code = strtoll(eq + 1, NULL, 10);
            }
        }
        const char *cmd = spec;
        size_t len = strlen(cmd);
        if (len == 0 || len > 64) {
            fprintf(stderr, "measure: bad command length for %s\n", cmd);
            return 2;
        }
        size_t first_len = 0;
        for (long i = 0; i < iterations; i++) {
            memset(out, 0xCD, CAP);
            double start = now_ms();
            int64_t n = invoke((const uint8_t *)cmd, (uint64_t)len, out, CAP);
            double ms = now_ms() - start;
            if (expect_ok) {
                if (n <= 0 || (uint64_t)n > CAP) {
                    fprintf(stderr, "measure: %s call %ld returned %lld\n", cmd, i, (long long)n);
                    return 5;
                }
                if (i == 0) {
                    memcpy(first, out, (size_t)n);
                    first_len = (size_t)n;
                } else if ((size_t)n != first_len || memcmp(first, out, first_len) != 0) {
                    fprintf(stderr, "measure: %s call %ld changed the reply bytes\n", cmd, i);
                    return 6;
                }
            } else if (n != expect_code) {
                fprintf(stderr, "measure: %s call %ld returned %lld, want %lld\n",
                    cmd, i, (long long)n, (long long)expect_code);
                return 7;
            }
            printf("call\t%s\t%ld\t%.3f\t%lld\n", cmd, i, ms, (long long)n);
        }
    }
    free(out);
    free(first);
    return 0;
}

static int run(int argc, char **argv) {
    if (argc == 3 && strcmp(argv[1], "self-test") == 0)
        return self_test(load(argv[2]));
    if (argc >= 5 && strcmp(argv[1], "measure") == 0) {
        char *end = NULL;
        long iterations = strtol(argv[3], &end, 10);
        if (!end || *end != '\0' || iterations < 1 || iterations > 64) {
            fprintf(stderr, "measure: iterations must be an integer from 1 to 64\n");
            return 2;
        }
        return measure(load(argv[2]), iterations, argc - 4, argv + 4);
    }
    fprintf(stderr, "usage: %s self-test DYLD | measure DYLD ITERATIONS CMD[=EXPECT]...\n", argv[0]);
    return 2;
}

int main(int argc, char **argv) {
    double start = now_ms();
    int code = run(argc, argv);
    printf("span\t%.3f\n", now_ms() - start);
    return code;
}
EOF
cc -O2 -Wall -Wextra -o "$out/driver" "$out/driver.c"

if ! "$out/driver" self-test "$dylib" > "$out/self-test.tsv" 2> "$out/self-test.log"; then
    cat "$out/self-test.log" >&2
    echo "FAIL driver self-test" >&2
    exit 1
fi
awk -F'\t' '$1 == "self-test" && $2 == "ok" { found = 1 } END { exit !found }' "$out/self-test.tsv" \
    || { echo "FAIL self-test record missing" >&2; exit 1; }

# startup is an unrecorded operation: the pinned adapter returns -3 only
# after loading the catalog, creating a fresh runtime and verifying the
# signed catalog, which isolates that startup work from activate and invoke.
commands="startup=-3 lyrics=ok search=ok BSTsnWoslP4=ok"

: > "$out/cold.tsv"
: > "$out/steady.tsv"
: > "$out/steady-calls.tsv"

time_rss_bytes() {
    awk '/maximum resident set size/ { print $1; exit }' "$1"
}

run_cell() { # phase name spec iterations
    phase=$1 name=$2 spec=$3 count=$4
    tsv="$out/$phase-$name-$run.tsv"
    log="$out/$phase-$name-$run.log"
    tf="$out/$phase-$name-$run.time"
    if ! /usr/bin/time -l -o "$tf" "$timer" -k 5 "$measure_seconds" \
        "$out/driver" measure "$dylib" "$count" "$spec" > "$tsv" 2> "$log"; then
        cat "$log" >&2
        echo "FAIL $phase $name run $run" >&2
        exit 1
    fi
    calls=$(awk -F'\t' '$1 == "call" { n++ } END { print n + 0 }' "$tsv")
    [ "$calls" -eq "$count" ] || {
        echo "FAIL $phase $name run $run: expected $count call records, got $calls" >&2
        exit 1
    }
    span=$(awk -F'\t' '$1 == "span" { print $2; exit }' "$tsv")
    rss=$(time_rss_bytes "$tf")
    dlopen_ms=$(awk -F'\t' '$1 == "dlopen" { print $2; exit }' "$tsv")
    [ -n "$span" ] && [ -n "$rss" ] && [ -n "$dlopen_ms" ] || {
        echo "FAIL $phase $name run $run: could not parse timing output" >&2
        exit 1
    }
    if [ "$phase" = cold ]; then
        call_ms=$(awk -F'\t' '$1 == "call" { print $4; exit }' "$tsv")
        printf '%s\t%s\t%s\t%s\t%s\t%s\n' \
            "$name" "$run" "$span" "$rss" "$dlopen_ms" "$call_ms" >> "$out/cold.tsv"
    else
        printf '%s\t%s\t%s\t%s\n' "$name" "$run" "$span" "$rss" >> "$out/steady.tsv"
        awk -F'\t' -v name="$name" -v run="$run" \
            '$1 == "call" { printf "%s\t%s\t%s\t%s\n", name, run, $3, $4 }' \
            "$tsv" >> "$out/steady-calls.tsv"
    fi
}

ncommands=0
for spec in $commands; do
    ncommands=$((ncommands + 1))
    name=${spec%%=*}
    run=1
    while [ "$run" -le "$runs" ]; do
        run_cell cold "$name" "$spec" 1
        run_cell steady "$name" "$spec" "$iterations"
        run=$((run + 1))
    done
done

median() {
    sort -n | awk '{ v[NR] = $1 } END {
        if (NR == 0) { print "na"; exit }
        if (NR % 2 == 1) print v[int((NR + 1) / 2)]
        else printf "%.3f\n", (v[int(NR / 2)] + v[int(NR / 2) + 1]) / 2
    }'
}
maximum() {
    sort -n | awk 'END { if (NR == 0) print "na"; else print $1 }'
}
col_values() { # file name column
    awk -F'\t' -v n="$2" -v c="$3" '$1 == n { print $c }' "$1"
}

repo_sha=$(git -C "$here/../.." rev-parse --short HEAD)
self_test_dlopen=$(awk -F'\t' '$1 == "dlopen" { print $2; exit }' "$out/self-test.tsv")
printf 'signed runtime C ABI probe measurements (offline pinned isolated build)\n'
printf 'host: macOS %s, %s, %s bytes RAM, %s CPUs, repo %s\n' \
    "$(sw_vers -productVersion)" "$(sysctl -n machdep.cpu.brand_string)" \
    "$(sysctl -n hw.memsize)" "$(sysctl -n hw.ncpu)" "$repo_sha"
printf 'dylib: libprovider_host_probe.dylib, %s bytes (%s profile, working-tree adapter source)\n' "$dylib_bytes" "$profile"
printf 'runs: %s fresh processes per cell; steady iterations per process: %s\n' "$runs" "$iterations"
printf 'self-test: ok (ABI refusals, intact short-buffer tail, unrecorded operation -3; dlopen %s ms)\n' \
    "$self_test_dlopen"
printf 'commands: startup returns -3 after fresh runtime creation and signed catalog verification, before command dispatch; the others replay recorded fixtures\n'
printf 'span_ms is measured inside the driver (main() entry to exit; exec before main is excluded); rss_bytes is the /usr/bin/time -l process-tree peak\n'

printf '\ncold process (fresh process, one call):\n'
printf '%-12s %12s %12s %12s %16s\n' command span_ms call_ms dlopen_ms rss_bytes
printf '%-12s %12s %12s %12s %16s\n' '' '(median)' '(median)' '(median)' '(max)'
for spec in $commands; do
    name=${spec%%=*}
    printf '%-12s %12s %12s %12s %16s\n' "$name" \
        "$(col_values "$out/cold.tsv" "$name" 3 | median)" \
        "$(col_values "$out/cold.tsv" "$name" 6 | median)" \
        "$(col_values "$out/cold.tsv" "$name" 5 | median)" \
        "$(col_values "$out/cold.tsv" "$name" 4 | maximum)"
done

printf '\nsteady process (one fresh process, %s calls; every call still creates a fresh runtime):\n' "$iterations"
printf '%-12s %12s %16s %16s %16s\n' command span_ms first_call_ms later_calls_ms rss_bytes
printf '%-12s %12s %16s %16s %16s\n' '' '(median)' '(median)' '(median)' '(max)'
for spec in $commands; do
    name=${spec%%=*}
    printf '%-12s %12s %16s %16s %16s\n' "$name" \
        "$(col_values "$out/steady.tsv" "$name" 3 | median)" \
        "$(awk -F'\t' -v n="$name" '$1 == n && $3 == 0 { print $4 }' "$out/steady-calls.tsv" | median)" \
        "$(awk -F'\t' -v n="$name" '$1 == n && $3 > 0 { print $4 }' "$out/steady-calls.tsv" | median)" \
        "$(col_values "$out/steady.tsv" "$name" 4 | maximum)"
done

total=$((runs * ncommands * 2))
printf '\nPASS self-test and %s measured processes; observations only, no performance targets\n' "$total"

if [ "${MEASURE_VERBOSE:-0}" = 1 ]; then
    for f in "$out"/cold.tsv "$out"/steady.tsv "$out"/steady-calls.tsv "$out"/*.time "$out"/*.log; do
        echo "--- $f" >&2
        cat "$f" >&2
    done
fi
