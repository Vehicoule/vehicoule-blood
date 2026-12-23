#!/bin/sh
# Builds and runs the standalone macOS audio probe. Generates a deterministic
# tone WAV in a temporary directory, exercises real OS decoding and offline
# manual rendering (no audible output), and checks seeking and local file loss
# by sample content. No UI, no network. Temp files are cleaned up.
set -eu
cd "$(dirname "$0")"

[ "$(uname -s)" = Darwin ] || { echo "audio probe requires macOS" >&2; exit 1; }

out=$(mktemp -d)
trap 'rm -rf "$out"' EXIT

swiftc -parse-as-library -O -o "$out/audio" audio.swift

timer=$(command -v gtimeout || command -v timeout) || {
    echo "Install timeout or gtimeout" >&2
    exit 1
}
TMPDIR="$out" "$timer" -k 5 60 "$out/audio"
