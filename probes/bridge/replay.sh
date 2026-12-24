#!/bin/sh
set -eu
cd "$(dirname "$0")"
out=$(mktemp -d)
trap 'rm -rf "$out"' EXIT
(cd ../compat && blood build --dev -o "$out/compat")
"${DART:-dart}" wire_test.dart
"${DART:-dart}" client_test.dart
"${DART:-dart}" lyrics_project_test.dart
"${DART:-dart}" downloads_test.dart
"${DART:-dart}" local_files_test.dart
"${DART:-dart}" replay.dart "$out/compat"
