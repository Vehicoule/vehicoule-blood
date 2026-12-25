#!/bin/sh
# Builds and runs the standalone macOS book probe. Generates an original
# multilingual book in a temporary directory, anchors a UTF-8 passage across
# two CoreText reflows, generates a fixed-layout PDF read back through PDFKit,
# and checks reopen, resume, source loss and resume from a local copy by
# content. No display, no network. Temp files are cleaned up.
set -eu
cd "$(dirname "$0")"

[ "$(uname -s)" = Darwin ] || { echo "books probe requires macOS" >&2; exit 1; }

out=$(mktemp -d)
trap 'rm -rf "$out"' EXIT

swiftc -parse-as-library -O -o "$out/books" books.swift

timer=$(command -v gtimeout || command -v timeout) || {
    echo "Install timeout or gtimeout" >&2
    exit 1
}
TMPDIR="$out" "$timer" -k 5 60 "$out/books"
