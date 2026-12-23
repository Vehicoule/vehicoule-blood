#!/bin/sh
set -eu
cd "$(dirname "$0")"
out=$(mktemp -d)
trap 'rm -rf "$out"' EXIT
timer=$(command -v gtimeout || command -v timeout)
sh audio_adapter.sh "$out/audio.dylib"
sh book_adapter.sh "$out/books.dylib"
blood build --dev -o "$out/media"
mkdir "$out/books" "$out/books_copy"
"$timer" -k 5 30 "$out/media" save "$out"
"$timer" -k 5 30 "$out/media" restore "$out"
echo "PASS Blood restart, local audio fallback, UTF-8 passage and PDF page"
