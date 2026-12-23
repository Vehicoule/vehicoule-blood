#!/bin/sh
# macOS only. Build the reference runtime and signed fixture from isolated pins.
set -eu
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
"$timer" -k 5 "$seconds" cargo test --manifest-path "$host/Cargo.toml" --locked --offline --lib --quiet
"$timer" -k 5 "$seconds" cargo build --manifest-path "$host/Cargo.toml" --locked --offline --quiet
(cd "$here" && blood build --dev -o "$out/lyrics")
cp "$CARGO_TARGET_DIR/debug/libprovider_host_probe.dylib" "$out/"
"$timer" -k 5 30 "$out/lyrics"
echo "PASS signed LRCLIB lyrics and YTM search, resolution and disablement via Blood"
