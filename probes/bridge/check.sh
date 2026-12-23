#!/bin/sh
set -eu
cd "$(dirname "$0")"
out=$(mktemp -d)
trap 'rm -rf "$out"' EXIT
blood build bridgeprobe.open_session --emit cdylib --emit-header "$out/probe.h" -o "$out/probe.dylib"
"${DART:-dart}" smoke.dart "$out/probe.dylib"
