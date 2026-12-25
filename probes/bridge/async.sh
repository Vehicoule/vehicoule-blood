#!/bin/sh
# Builds the Blood bridge cdylib and the native owner-thread probe, then runs
# the asynchronous Dart driver in both modes. No dependencies beyond the
# pinned Blood toolchain, a C compiler, Node.js and Dart. Temp files are cleaned up.
set -eu
cd "$(dirname "$0")"
out=$(mktemp -d)
trap 'rm -rf "$out"' EXIT

blood build bridgeprobe.open_session --emit cdylib --emit-header "$out/probe.h" -o "$out/probe.dylib"
cc -dynamiclib -std=c11 -Wall -Wextra -Wpedantic -Werror -I"$out" async.c "$out/probe.dylib" -o "$out/async.dylib" -Wl,-rpath,"$out"

dart_bin="${DART:-dart}"
# Bound native joins as well as Dart futures.
node --input-type=module - "$dart_bin" "$out" <<'JS'
import { execFileSync } from 'node:child_process'
const [dart, out] = process.argv.slice(2)
execFileSync(dart, ["owner_test.dart", out + "/async.dylib"], { timeout: 30000, killSignal: "SIGKILL", stdio: "inherit" })
execFileSync(dart, ["durable_test.dart", out + "/async.dylib"], { timeout: 30000, killSignal: "SIGKILL", stdio: "inherit" })
execFileSync(dart, ["settings_test.dart", out + "/async.dylib"], { timeout: 30000, killSignal: "SIGKILL", stdio: "inherit" })
execFileSync(dart, ["lifecycle_test.dart", out + "/async.dylib"], { timeout: 30000, killSignal: "SIGKILL", stdio: "inherit" })
execFileSync(dart, ["push_stream_test.dart", out + "/async.dylib"], { timeout: 30000, killSignal: "SIGKILL", stdio: "inherit" })
execFileSync(dart, ["multi_client_test.dart", out + "/async.dylib"], { timeout: 30000, killSignal: "SIGKILL", stdio: "inherit" })
for (const options of [[], ['--cross-thread']]) {
  execFileSync(dart, ['async.dart', out + '/async.dylib', out + '/probe.dylib', ...options],
    { timeout: 30000, killSignal: 'SIGKILL', stdio: 'inherit' })
}
JS
