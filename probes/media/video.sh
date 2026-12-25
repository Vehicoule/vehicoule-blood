#!/bin/sh
# Builds and runs the standalone macOS video probe. Encodes deterministic
# colored frames to a local ProRes 4444 file in a temporary directory, exercises
# real OS decoding (no display, no network), and checks frame content,
# timestamps, seeking and local file loss by pixel content. Temp files are
# cleaned up.
set -eu
cd "$(dirname "$0")"

[ "$(uname -s)" = Darwin ] || { echo "video probe requires macOS" >&2; exit 1; }

out=$(mktemp -d)
trap 'rm -rf "$out"' EXIT

blood build --dev -o "$out/checkpoint"
swiftc -O -o "$out/video" video.swift

timer=$(command -v gtimeout || command -v timeout) || {
    echo "Install timeout or gtimeout" >&2
    exit 1
}
TMPDIR="$out" "$timer" -k 5 60 "$out/video" "$out/checkpoint"
