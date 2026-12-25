#!/bin/sh
# macOS only. Cross-build the reference host adapter from the host.sh archives.
# Usage: android.sh [output.so] — without an argument the .so stays in the temp dir.
set -eu
fail() { echo "error: $*" >&2; exit 1; }
output_so=${1:-}
[ "$(uname -s)" = Darwin ] || fail "this probe requires the macOS NDK toolchain"
for tool in cargo rustc git tar; do
    command -v "$tool" >/dev/null 2>&1 || fail "$tool not found on PATH"
done
here=$(cd "$(dirname "$0")" && pwd)
reference="$here/../../../vehicoule"
pin=fdbb0820e47b6c6c59d0eca2e90a6a992217fe4e
git -C "$reference" cat-file -e "$pin^{commit}" 2>/dev/null || {
    echo "Expected vehicoule commit $pin" >&2
    exit 1
}

ndk_pinned="$HOME/Library/Android/sdk/ndk/30.0.16248370"
if [ -z "${ANDROID_NDK_HOME:-}" ]; then
    ANDROID_NDK_HOME=$ndk_pinned
fi
ANDROID_NDK_ROOT=$ANDROID_NDK_HOME
export ANDROID_NDK_HOME ANDROID_NDK_ROOT
ndk_bin="$ANDROID_NDK_HOME/toolchains/llvm/prebuilt/darwin-x86_64/bin"
linker="$ndk_bin/aarch64-linux-android28-clang"
ar="$ndk_bin/llvm-ar"
readelf="$ndk_bin/llvm-readelf"
nm="$ndk_bin/llvm-nm"
for tool in "$linker" "$ar" "$readelf" "$nm"; do
    [ -x "$tool" ] || fail "required NDK executable not found: $tool"
done

target=aarch64-linux-android
target_libdir=$(rustc --print target-libdir --target "$target" 2>/dev/null) ||
    fail "rustc does not support $target"
set -- "$target_libdir"/libstd-*.rlib
[ -f "$1" ] || fail "no cached Rust standard library for $target at $target_libdir"
export CARGO_TARGET_AARCH64_LINUX_ANDROID_LINKER="$linker"
export CC_aarch64_linux_android="$linker"
export AR_aarch64_linux_android="$ar"
export CARGO_TARGET_AARCH64_LINUX_ANDROID_RUSTFLAGS="-C link-arg=-Wl,-z,max-page-size=16384"

. "$here/pinned.sh"
root="$out/experiment"
host="$root/blood/probes/providers/host"
mkdir -p "$root/vehicoule" "$root/vehicoule-plugins" "$host/src"
tar -xf "$out/plugins.tar" -C "$root/vehicoule-plugins"
git -C "$reference" archive -o "$out/runtime.tar" "$pin" Cargo.toml crates
tar -xf "$out/runtime.tar" -C "$root/vehicoule"
cp "$here/host/Cargo.toml" "$here/host/Cargo.lock" "$host/"
cp "$here/host/src/lib.rs" "$here/host/src/live.rs" "$here/host/src/sdk_ffi.rs" "$host/src/"

if [ "${VCP_BLOOD_PLUGINS:-0}" = "1" ]; then
    sh "$here/blood-v12-patch.sh" "$root"
fi

set -- --manifest-path "$host/Cargo.toml" --target "$target" --release --locked --offline --quiet
if [ "${VCP_LIVE:-0}" = "1" ]; then
    set -- "$@" --features live
fi
"$timer" -k 5 "$seconds" cargo build "$@"

so="$CARGO_TARGET_DIR/$target/release/libprovider_host_probe.so"
[ -s "$so" ] || fail "cargo produced no $so"
"$readelf" -h "$so" > "$out/header.txt"
grep -q 'Class:.*ELF64' "$out/header.txt" || fail "expected an ELF64 binary"
grep -q 'Type:.*DYN' "$out/header.txt" || fail "expected a shared object"
grep -q 'Machine:.*AArch64' "$out/header.txt" || fail "expected an AArch64 binary"
"$readelf" -d "$so" > "$out/dynamic.txt"
grep -Fq 'Shared library: [libc.so]' "$out/dynamic.txt" || fail "libc.so is not linked"
grep -Fq 'Shared library: [libdl.so]' "$out/dynamic.txt" || fail "libdl.so is not linked"
"$nm" -D --defined-only "$so" > "$out/symbols.txt"
for sym in \
    fixture_invoke fixture_session_open fixture_session_open_trust \
    fixture_session_activate fixture_session_reactivate fixture_session_deactivate \
    fixture_session_invoke fixture_session_close \
    vcp_open vcp_status vcp_activate vcp_reactivate vcp_deactivate \
    vcp_search vcp_lyrics_search vcp_resolve vcp_lyrics \
    vcp_catalog_home vcp_catalog_album vcp_catalog_artist vcp_catalog_playlist \
    vcp_catalog_explore vcp_catalog_moods_genres vcp_catalog_category \
    vcp_artwork vcp_resolve_playback_url vcp_last_error vcp_close; do
    grep -Eq "[[:space:]]T[[:space:]]${sym}\$" "$out/symbols.txt" ||
        fail "$sym is not exported"
done
"$readelf" -lW "$so" > "$out/loads.txt"
awk '$1 == "LOAD" { count++; if ($NF != "0x4000") exit 1 } END { if (!count) exit 1 }' \
    "$out/loads.txt" || fail "LOAD segments are not aligned to 16 KiB"

if [ -n "$output_so" ]; then
    cp "$so" "$output_so"
    echo "copied $so to $output_so"
fi

mode="offline"
if [ "${VCP_LIVE:-0}" = "1" ]; then
    mode="live"
fi
echo "PASS Android arm64 API 28 reference host adapter cross-build ($mode); static ELF checks only"
