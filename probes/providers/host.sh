#!/bin/sh
# macOS only. Build the reference runtime and signed fixture from isolated pins.
set -eu
unset VEHICOULE_PROVIDER_MODE
case "$*" in
    ""|measure-reuse|live-lyrics|live-ytm) ;;
    *) echo "usage: sh host.sh [measure-reuse|live-lyrics|live-ytm]" >&2; exit 2 ;;
esac
here=$(cd "$(dirname "$0")" && pwd)
reference="$here/../../../vehicoule"
pin=fdbb0820e47b6c6c59d0eca2e90a6a992217fe4e
[ "$(git -C "$reference" rev-parse HEAD)" = "$pin" ] || { echo "Expected vehicoule at $pin" >&2; exit 1; }
. "$here/pinned.sh"
root="$out/experiment"
host="$root/blood/probes/providers/host"
mkdir -p "$root/vehicoule" "$root/vehicoule-plugins" "$host/src"
tar -xf "$out/plugins.tar" -C "$root/vehicoule-plugins"
git -C "$reference" archive -o "$out/runtime.tar" "$pin" Cargo.toml crates
tar -xf "$out/runtime.tar" -C "$root/vehicoule"
cp "$here/host/Cargo.toml" "$here/host/Cargo.lock" "$host/"
cp "$here"/host/src/*.rs "$host/src/"
if [ "${1:-}" = measure-reuse ]; then
    "$timer" -k 5 "$seconds" cargo test --manifest-path "$host/Cargo.toml" --locked --offline \
        --release --features live --lib --quiet -- --include-ignored --nocapture --test-threads=1
    exit 0
fi
if [ "${1:-}" = live-lyrics ] || [ "${1:-}" = live-ytm ]; then
    "$timer" -k 5 "$seconds" cargo build --manifest-path "$host/Cargo.toml" --locked --offline --features live --quiet
    (cd "$here" && blood build --dev -o "$out/live")
    cp "$CARGO_TARGET_DIR/debug/libprovider_host_probe.dylib" "$out/"
    # Without the explicit opt-in, the live adapter must refuse the fixture command.
    code=0
    "$timer" -k 5 30 "$out/live" 2>"$out/refusal.log" || code=$?
    [ "$code" -eq 5 ] && grep -q 'live build refuses fixture commands' "$out/refusal.log" || {
        echo "Unexpected live mode admission result" >&2
        exit 1
    }
    VEHICOULE_PROVIDER_MODE="$1" "$timer" -k 5 35 "$out/live"
    echo "PASS $1 with signed guest, Blood and grant retirement"
    exit 0
fi
"$timer" -k 5 "$seconds" cargo test --manifest-path "$host/Cargo.toml" --locked --offline --features live --lib --quiet
"$timer" -k 5 "$seconds" cargo build --manifest-path "$host/Cargo.toml" --locked --offline --quiet
(cd "$here" && blood build --dev -o "$out/lyrics")
cp "$CARGO_TARGET_DIR/debug/libprovider_host_probe.dylib" "$out/"
"$timer" -k 5 30 "$out/lyrics"
echo "PASS signed LRCLIB lyrics and YTM search, resolution and disablement via Blood"
