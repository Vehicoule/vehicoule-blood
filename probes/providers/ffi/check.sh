#!/bin/sh
# Verify the FFI probe: Blood calls a bounded C echo with failure codes.
# Links probe.c natively and runs deterministic tests including short buffers.
# Standalone package, not a workspace member. Aim: future D06 native host adapter.
set -eu
cd "$(dirname "$0")"
out=$(mktemp -d)
trap 'rm -rf "$out"' EXIT
blood test
blood build ffiprobe.main -o "$out/ffiprobe"
"$out/ffiprobe"
echo "PASS: native FFI echo linked; bounds and failure codes verified"
