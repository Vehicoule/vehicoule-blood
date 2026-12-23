#!/bin/sh
set -eu
cd "$(dirname "$0")"
shell=${VEHICOULE_FLUTTER:-"../../../vehicoule/apps/flutter"}
out=$(mktemp -d)
trap 'rm -rf "$out"' EXIT
blood build bridgeprobe.open_session --emit cdylib --emit-header "$out/probe.h" -o "$out/probe.dylib"
cc -dynamiclib -std=c11 -Wall -Wextra -Wpedantic -Werror -I"$out" async.c "$out/probe.dylib" -o "$out/async.dylib" -Wl,-rpath,"$out"
mkdir -p "$out/shell/test"
cp -R "$shell/lib" "$shell/fonts" "$shell/pubspec.yaml" "$shell/pubspec.lock" "$out/shell/"
cp client.dart owner.dart wire.dart "$out/shell/test/"
cp flutter/favorite_test.dart.in "$out/shell/test/favorite_test.dart"
export BLOOD_OWNER="$out/async.dylib"
cd "$out/shell"
flutter pub get --offline --enforce-lockfile
node --input-type=module <<'JS'
import { execFileSync } from 'node:child_process'
execFileSync('flutter', ['test', '--no-pub', '--reporter', 'expanded', 'test/favorite_test.dart'],
  { timeout: 90000, killSignal: 'SIGKILL', stdio: 'inherit' })
JS
