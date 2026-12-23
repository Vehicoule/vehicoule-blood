#!/bin/sh
# Replay only the signed catalogue, never the runner's unsigned staging mode.
set -eu

repo=${VEHICOULE_PLUGINS:-"$(dirname "$0")/../../../vehicoule-plugins"}
revision=5e7bdd44eca1660825f5667f61e96e9dc7473852
seconds=${REPLAY_TIMEOUT:-300}
case "$seconds" in
    *[!0-9]*|0*) echo "REPLAY_TIMEOUT must be a positive integer" >&2; exit 2 ;;
esac
if [ "$(git -C "$repo" rev-parse HEAD)" != "$revision" ]; then
    echo "Expected vehicoule-plugins at $revision" >&2
    exit 1
fi
timer=$(command -v gtimeout || command -v timeout) || {
    echo "Install timeout or gtimeout" >&2
    exit 1
}

# Isolate the trust anchor, runner, fixtures and guest bytes from local edits.
out=$(mktemp -d)
trap 'rm -rf "$out"' EXIT
git -C "$repo" archive -o "$out/plugins.tar" "$revision"
tar -xf "$out/plugins.tar" -C "$out"
cd "$out"
export CARGO_NET_OFFLINE=true CARGO_TARGET_DIR="$out/target"
# The runner verifies signatures at the current time, then checks sizes, hashes
# and imports before invoking each guest. Propagate failures and timeouts.
"$timer" -k 5 "$seconds" cargo run --locked --offline --quiet -p vehicoule-conformance
