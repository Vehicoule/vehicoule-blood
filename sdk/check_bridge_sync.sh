#!/bin/sh
# Check the actual SDK resolution used by Flutter. Never generate adapter copies.
set -eu
sdk=$(cd "$(dirname "$0")" && pwd -P)
flutter=${VEHICOULE_FLUTTER:-"$sdk/../../vehicoule/apps/flutter"}
while [ "$#" -gt 0 ]; do
    case "$1" in
        --check) shift ;;
        --flutter) flutter=${2:?missing Flutter directory}; shift 2 ;;
        *) echo "usage: $0 [--check] [--flutter PATH]" >&2; exit 2 ;;
    esac
done
for name in client wire owner shell_path provider_client; do
    file="$flutter/lib/blood/blood_$name.dart"
    [ -f "$file" ] && [ "$(cat "$file")" = "export 'package:vehicoule_blood_sdk/$name.dart';" ] ||
        { echo "unexpected Flutter SDK export: $file" >&2; exit 1; }
done
exec dart --packages="$flutter/.dart_tool/package_config.json" "$sdk/check_package.dart" "$sdk"
