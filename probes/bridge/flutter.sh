#!/bin/sh
set -eu
cd "$(dirname "$0")"
shell=${VEHICOULE_FLUTTER:-"../../apps/flutter"}
scratch=$(mktemp -d)
trap 'rm -rf "$scratch"' EXIT
# Mirror the monorepo SDK layout used by Flutter's locked path dependency.
out="$scratch/apps/flutter"
mkdir -p "$scratch" "$out/test"
ln -s "$(cd ../../sdk && pwd -P)" "$scratch/sdk"
blood build bridgeprobe.open_session --emit cdylib --emit-header "$out/probe.h" -o "$out/probe.dylib"
cc -dynamiclib -std=c11 -Wall -Wextra -Wpedantic -Werror -I"$out" async.c "$out/probe.dylib" -o "$out/async.dylib" -Wl,-rpath,"$out"
cp -R "$shell/lib" "$shell/fonts" "$shell/pubspec.yaml" "$shell/pubspec.lock" "$out/"
cp flutter/favorite_test.dart.in "$out/test/favorite_test.dart"
export BLOOD_OWNER="$out/async.dylib"
cd "$out"
flutter pub get --offline --enforce-lockfile
node --input-type=module <<'JS'
import { execFileSync } from 'node:child_process'
execFileSync('flutter', ['test', '--no-pub', '--reporter', 'expanded', 'test/favorite_test.dart'],
  { timeout: 90000, killSignal: 'SIGKILL', stdio: 'inherit' })
JS
