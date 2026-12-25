#!/bin/sh
# Builds and runs the standalone macOS bookmark probe. Generates a deterministic
# stereo WAV and a UTF-8 book file in a temporary directory, exercises real
# URL.bookmarkData(.minimalBookmark) creation and resolution, proves bookmark
# data tracks moved files, proves chmod 0000 revocation fails with EACCES on the
# bookmark-resolved URL, then restores permission, creates fresh bookmarks and
# relinks. No UI, no network. Temp files are cleaned up.
set -eu
cd "$(dirname "$0")"

[ "$(uname -s)" = Darwin ] || { echo "bookmark probe requires macOS" >&2; exit 1; }

out=$(mktemp -d)
trap 'rm -rf "$out"' EXIT

swiftc -parse-as-library -O -o "$out/bookmark" bookmark.swift

timer=$(command -v gtimeout || command -v timeout) || {
    echo "Install timeout or gtimeout" >&2
    exit 1
}
TMPDIR="$out" "$timer" -k 5 60 "$out/bookmark"
