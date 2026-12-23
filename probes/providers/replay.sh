#!/bin/sh
# Replay only the signed catalogue, never the runner's unsigned staging mode.
set -eu

. "$(dirname "$0")/pinned.sh"
# The runner verifies signatures at the current time, then checks sizes, hashes
# and imports before invoking each guest. Propagate failures and timeouts.
"$timer" -k 5 "$seconds" cargo run --locked --offline --quiet -p vehicoule-conformance
