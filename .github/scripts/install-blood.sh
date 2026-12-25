#!/bin/sh
# Install Blood 0.0.22 from the official anomalyco/blood GitHub release.
#
# Downloads the platform archive plus the release SHA256SUMS.txt, verifies
# the archive SHA-256 (and, for the macOS archive, the in-repo pin recorded
# in flake.nix), extracts to "$RUNNER_TEMP/blood" and appends the directory
# containing the blood executable to "$GITHUB_PATH" when it is set.
# Fails closed on unknown OS/arch, checksum mismatch or missing tools.
# Uses no secrets or tokens: the release is public.
set -eu

version="0.0.22"
release_url="https://github.com/anomalyco/blood/releases/download/v$version"

fail() {
    echo "install-blood: error: $*" >&2
    exit 1
}

[ -n "${RUNNER_TEMP:-}" ] || fail "RUNNER_TEMP is not set"
case "$RUNNER_TEMP" in
    /) fail "refusing to use RUNNER_TEMP=$RUNNER_TEMP" ;;
esac
command -v curl >/dev/null 2>&1 || fail "curl is required"
command -v tar >/dev/null 2>&1 || fail "tar is required"

os=$(uname -s)
arch=$(uname -m)
case "$os/$arch" in
    Linux/x86_64)
        asset="blood-$version-linux-x86_64.tar.gz"
        ;;
    Darwin/arm64)
        asset="blood-$version-macos-arm64.tar.gz"
        ;;
    *)
        fail "unsupported OS/arch '$os/$arch' (supported: Linux/x86_64, Darwin/arm64)"
        ;;
esac

work=$(mktemp -d "${TMPDIR:-/tmp}/install-blood.XXXXXX")
trap 'rm -rf "$work"' EXIT

curl -fsSL -o "$work/SHA256SUMS.txt" "$release_url/SHA256SUMS.txt"
curl -fsSL -o "$work/$asset" "$release_url/$asset"

# Release checksums use the coreutils format: "<sha256>  <name>" with an
# optional "*" binary-mode marker before the name.
expected=$(awk -v f="$asset" '
    {
        name = $2
        sub(/^\*/, "", name)
        sub(/\r$/, "", name)
        if (name == f && length($1) == 64 && $1 !~ /[^0-9a-fA-F]/) {
            print $1
            exit
        }
    }
' "$work/SHA256SUMS.txt")
[ -n "$expected" ] || fail "no SHA-256 entry for $asset in the release SHA256SUMS.txt"
expected=$(printf '%s' "$expected" | tr 'A-F' 'a-f')

# Defense in depth for the macOS archive: the release checksum must agree
# with the archive pin recorded in flake.nix
# (sha256-wlmQ7/F4ffChvgSmYXP19Gwy0MnJB2bsOyinDW8X1cQ=).
case "$asset" in
    blood-0.0.22-macos-arm64.tar.gz)
        pin="c25990eff1787df0a1be04a66173f5f46c32d0c9c90766ec3b28a70d6f17d5c4"
        [ "$expected" = "$pin" ] || fail "release checksum for $asset disagrees with the flake.nix pin"
        ;;
esac

if command -v sha256sum >/dev/null 2>&1; then
    actual=$(sha256sum "$work/$asset" | awk '{ print $1 }')
elif command -v shasum >/dev/null 2>&1; then
    actual=$(shasum -a 256 "$work/$asset" | awk '{ print $1 }')
else
    fail "no SHA-256 tool available (need sha256sum or shasum)"
fi
actual=$(printf '%s' "$actual" | tr 'A-F' 'a-f')
[ "$actual" = "$expected" ] || fail "SHA-256 mismatch for $asset: expected $expected, got $actual"

install_dir="$RUNNER_TEMP/blood"
rm -rf "$install_dir"
mkdir -p "$install_dir"
tar -xzf "$work/$asset" -C "$install_dir"

# The release archives extract flat (blood + std-store/ next to it), but
# locate the executable defensively in case a wrapping directory appears.
blood_bin="$install_dir/blood"
if [ ! -x "$blood_bin" ]; then
    blood_bin=$(find "$install_dir" -type f -name blood | head -n 1)
    if [ -z "$blood_bin" ] || [ ! -x "$blood_bin" ]; then
        fail "no executable blood binary found in $asset"
    fi
fi
blood_dir=$(dirname "$blood_bin")

version_output=$("$blood_bin" --version) || fail "installed blood --version failed"
case "$version_output" in
    *"$version"*) ;;
    *) fail "unexpected blood --version output: $version_output" ;;
esac

if [ -n "${GITHUB_PATH:-}" ]; then
    printf '%s\n' "$blood_dir" >> "$GITHUB_PATH"
fi

echo "install-blood: installed $version_output"
echo "install-blood: blood directory: $blood_dir"
if [ -z "${GITHUB_PATH:-}" ]; then
    echo "install-blood: GITHUB_PATH is not set; add it manually: export PATH=\"$blood_dir:\$PATH\""
fi
