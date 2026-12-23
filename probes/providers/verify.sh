#!/bin/sh
# Check the pinned release at the current time. Negative tests only mutate
# temporary copies and require the specific rejection from the official CLI.
set -eu
mode=${1:-verify}
case "$mode" in
    verify|self-test) ;;
    *) echo "usage: $0 [verify|self-test]" >&2; exit 2 ;;
esac
. "$(dirname "$0")/pinned.sh"
"$timer" -k 5 "$seconds" cargo build --offline --locked --quiet -p vehicoule-catalog
cli="$out/target/debug/vehicoule-catalog"
work="$out"
catalog="$out/catalog"
channel=team
pass=0

run_verify() {
    vdir=$1
    shift
    "$cli" verify --anchor "$vdir/trust-anchor.json" --catalog-dir "$vdir" "$@"
}

expect_fail_grep() {
    name=$1 pattern=$2
    shift 2
    if "$@" >"$work/last.log" 2>&1; then
        printf 'FAIL - %s (expected failure)\n' "$name" >&2
        cat "$work/last.log" >&2
        exit 1
    fi
    grep -q "$pattern" "$work/last.log" || {
        printf 'FAIL - %s (output lacks %s)\n' "$name" "$pattern" >&2
        cat "$work/last.log" >&2
        exit 1
    }
    pass=$((pass + 1))
    printf 'ok - %s\n' "$name"
}

# Flips one byte of a temporary copy so it differs from the signed artifact
# without changing its size. awk %c is used instead of printf octal escapes,
# which shells parse inconsistently.
flip_byte() {
    f=$1 off=$2
    cur=$(od -An -tu1 -j "$off" -N 1 "$f" | tr -d ' ')
    if [ "$cur" = 65 ]; then new=66; else new=65; fi
    awk -v b="$new" 'BEGIN { printf "%c", b }' \
        | dd of="$f" bs=1 seek="$off" count=1 conv=notrunc 2>/dev/null
    now=$(od -An -tu1 -j "$off" -N 1 "$f" | tr -d ' ')
    [ "$cur" != "$now" ] || {
        echo "self-test: byte flip at offset $off did not change $f" >&2
        exit 1
    }
}

run_verify "$catalog" --channel "$channel"
[ "$mode" = self-test ] || exit 0
cp -R "$catalog" "$work/cat-index"
sed -e 's/"revision": 9/"revision": 10/' "$work/cat-index/index.json" \
    > "$work/index.json"
grep -q '"revision": 10' "$work/index.json" \
    || { echo "self-test: index tamper pattern did not apply" >&2; exit 1; }
mv "$work/index.json" "$work/cat-index/index.json"
expect_fail_grep "catalog: tampered index refused (signature)" "signature" \
    run_verify "$work/cat-index" --channel "$channel"

cp -R "$catalog" "$work/cat-sha"
flip_byte "$work/cat-sha/dist/org.vehicoule.ytm-0.4.1.wasm" 100
expect_fail_grep "artifact: flipped byte refused (sha256)" "sha256" \
    run_verify "$work/cat-sha" --channel "$channel"

cp -R "$catalog" "$work/cat-size"
printf 'x' >> "$work/cat-size/dist/org.vehicoule.lrclib-0.3.0.wasm"
expect_fail_grep "artifact: appended byte refused (size cap)" "exceeds" \
    run_verify "$work/cat-size" --channel "$channel"

# Negative checks only: they prove the CLI enforces expiry and channel
# binding against the pinned index (expires 2027-01-21T23:10:46Z). Verify
# mode itself never passes --now.
expect_fail_grep "expiry: index past its expiry refused" "expired" \
    run_verify "$catalog" --channel "$channel" --now 2027-01-22T00:00:00Z
expect_fail_grep "channel: wrong channel refused" "channel" \
    run_verify "$catalog" --channel stable

printf "PASS %s negative catalogue checks\n" "$pass"
