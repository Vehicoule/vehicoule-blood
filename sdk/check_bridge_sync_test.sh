#!/bin/sh
set -eu
sdk=$(cd "$(dirname "$0")" && pwd)
app=${VEHICOULE_FLUTTER:-"$sdk/../../vehicoule/apps/flutter"}
sh "$sdk/check_bridge_sync.sh" --flutter "$app"
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
mkdir -p "$tmp/lib/blood"
cp "$app"/lib/blood/blood_*.dart "$tmp/lib/blood"
ln -s "$app/.dart_tool" "$tmp/.dart_tool"
printf '%s\n' 'library;' >"$tmp/lib/blood/blood_owner.dart"
if sh "$sdk/check_bridge_sync.sh" --flutter "$tmp"; then exit 1; fi
if sh "$sdk/check_bridge_sync.sh" --write --flutter "$tmp"; then exit 1; fi
test "$(cat "$tmp/lib/blood/blood_owner.dart")" = 'library;'
echo 'Adapter drift rejected and generation disabled.'
