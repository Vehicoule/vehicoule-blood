#!/bin/sh
# Unified Vehicoule SDK build script.
# Produces macOS (.dylib) and Android arm64 (.so) artifacts in:
#   sdk/dist/macos/          (libvehicoule_blood.dylib, libvehicoule_owner.dylib, libvehicoule_providers.dylib)
#   sdk/dist/android-arm64/  (libvehicoule_blood.so, libvehicoule_owner.so, libvehicoule_providers.so)
#
# Usage:
#   sh sdk/build.sh [all|macos|android|providers-macos|providers-android]
#
# The bridge owner libraries are built with VCA_PRODUCTION=1 so the
# diagnostic test hooks vca_set_gate/vca_pending (probes/bridge/async.c) are
# not exported; each platform re-checks the owner symbol set after building.
set -eu

fail() {
    echo "error: $*" >&2
    exit 1
}

target=${1:-all}
case "$target" in
    all|macos|android|providers-macos|providers-android) ;;
    *)
        echo "usage: sh sdk/build.sh [all|macos|android|providers-macos|providers-android]" >&2
        exit 2
        ;;
esac

sdk_dir=$(cd "$(dirname "$0")" && pwd)
repo=$(cd "$sdk_dir/.." && pwd)
dist_macos="$sdk_dir/dist/macos"
dist_android="$sdk_dir/dist/android-arm64"

if ! command -v dart >/dev/null 2>&1 && [ -x "$HOME/.local/flutter/bin/dart" ]; then
    PATH="$HOME/.local/flutter/bin:$PATH"
    export PATH
fi

VCP_LIVE=${VCP_LIVE:-0}
export VCP_LIVE
VCP_BLOOD_PLUGINS=${VCP_BLOOD_PLUGINS:-0}
export VCP_BLOOD_PLUGINS

VCP_SYMBOLS="vcp_open vcp_status vcp_activate vcp_reactivate vcp_deactivate vcp_search vcp_resolve vcp_lyrics vcp_lyrics_search vcp_last_error vcp_catalog_home vcp_catalog_album vcp_catalog_artist vcp_catalog_playlist vcp_catalog_explore vcp_catalog_moods_genres vcp_catalog_category vcp_artwork vcp_resolve_playback_url vcp_close"

# Changing the Mach-O install name invalidates the linker signature.
finalize_dylib() {
    install_name_tool -id "@loader_path/${1##*/}" "$1"
    codesign --force --sign - --timestamp=none "$1"
    codesign --verify --strict "$1"
}

build_providers_macos() {
    [ "$(uname -s)" = Darwin ] || fail "providers-macos requires macOS"
    for tool in cargo rustc git tar nm install_name_tool codesign; do
        command -v "$tool" >/dev/null 2>&1 || fail "$tool not found on PATH"
    done

    mkdir -p "$dist_macos"
    dest="$dist_macos/libvehicoule_providers.dylib"

    # Run inside a subshell so pinned.sh's cd and EXIT trap remain isolated.
    (
        here="$repo/probes/providers"
        reference="$here/../../../vehicoule"
        pin=fdbb0820e47b6c6c59d0eca2e90a6a992217fe4e
        git -C "$reference" cat-file -e "$pin^{commit}" 2>/dev/null ||
            fail "Expected vehicoule commit $pin"

        # shellcheck disable=SC1091
        VEHICOULE_PLUGINS="${VEHICOULE_PLUGINS:-"$here/../../../vehicoule-plugins"}"
        export VEHICOULE_PLUGINS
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

        set -- --manifest-path "$host/Cargo.toml" --release --locked --offline --quiet
        if [ "$VCP_LIVE" = "1" ]; then
            set -- "$@" --features live
        fi
        "$timer" -k 5 "$seconds" cargo build "$@"

        dylib="$CARGO_TARGET_DIR/release/libprovider_host_probe.dylib"
        [ -s "$dylib" ] || fail "cargo produced no $dylib"
        cp "$dylib" "$dest"
    )

    finalize_dylib "$dest"

    syms=$(nm -gU "$dest")
    for sym in $VCP_SYMBOLS; do
        printf '%s\n' "$syms" | grep -Eq "[[:space:]]T[[:space:]]_?${sym}\$" ||
            fail "$sym is not exported by $dest"
    done
    echo "ok: built $dest (VCP_LIVE=$VCP_LIVE VCP_BLOOD_PLUGINS=$VCP_BLOOD_PLUGINS)"
}

run_provider_dart_test() {
    command -v dart >/dev/null 2>&1 || fail "dart not found on PATH (check ~/.local/flutter/bin)"
    VCP_LIVE="$VCP_LIVE" dart "$sdk_dir/provider_client_test.dart" "$dist_macos/libvehicoule_providers.dylib"
}

build_bridge_macos() {
    [ "$(uname -s)" = Darwin ] || fail "macos bridge build requires macOS"
    for tool in blood cc install_name_tool nm codesign; do
        command -v "$tool" >/dev/null 2>&1 || fail "$tool not found on PATH"
    done

    mkdir -p "$dist_macos"
    tmp=$(mktemp -d)
    (
        trap 'rm -rf "$tmp"' EXIT
        cd "$repo/probes/bridge"
        blood build bridgeprobe.open_session \
            --emit cdylib \
            --emit-header "$tmp/probe.h" \
            -o "$dist_macos/libvehicoule_blood.dylib"
        finalize_dylib "$dist_macos/libvehicoule_blood.dylib"
        cc -dynamiclib -std=c11 -Wall -Wextra -Wpedantic -Werror \
            -DVCA_PRODUCTION=1 \
            -I"$tmp" "$repo/probes/bridge/async.c" \
            "$dist_macos/libvehicoule_blood.dylib" \
            -o "$dist_macos/libvehicoule_owner.dylib" \
            -Wl,-rpath,@loader_path
        finalize_dylib "$dist_macos/libvehicoule_owner.dylib"
    )
    # Post-build check: the production owner must not export the diagnostic
    # test hooks and must keep every symbol the Dart WireOwner looks up
    # (probes/bridge/owner.dart and the Flutter app's blood_owner.dart).
    owner_syms=$(nm -gU "$dist_macos/libvehicoule_owner.dylib")
    for sym in vca_set_gate vca_pending; do
        if printf '%s\n' "$owner_syms" | grep -Eq "[[:space:]]T[[:space:]]_?${sym}\$"; then
            fail "production owner exports diagnostic $sym"
        fi
    done
    for sym in vca_wire_start vca_shell_start vca_persistent_start vca_app_start vca_wire_send vca_wire_replace_load vca_wire_set_region vca_wire_set_provider_disabled vca_wire_device_check vca_wire_set_saved vca_stop vca_release; do
        printf '%s\n' "$owner_syms" | grep -Eq "[[:space:]]T[[:space:]]_?${sym}\$" ||
            fail "$sym is not exported by $dist_macos/libvehicoule_owner.dylib"
    done
    echo "ok: built $dist_macos/libvehicoule_blood.dylib and $dist_macos/libvehicoule_owner.dylib"
}

build_providers_android() {
    mkdir -p "$dist_android"
    VCP_LIVE="$VCP_LIVE" VCP_BLOOD_PLUGINS="$VCP_BLOOD_PLUGINS" sh "$repo/probes/providers/android.sh" "$dist_android/libvehicoule_providers.so"
    echo "ok: built $dist_android/libvehicoule_providers.so (VCP_LIVE=$VCP_LIVE VCP_BLOOD_PLUGINS=$VCP_BLOOD_PLUGINS)"
}

build_bridge_android() {
    mkdir -p "$dist_android"
    tmp=$(mktemp -d)
    (
        trap 'rm -rf "$tmp"' EXIT
        # VCA_PRODUCTION=1 compiles the diagnostic test hooks (vca_set_gate,
        # vca_pending) out of the owner library; probes/bridge/android.sh
        # post-build checks the exported symbol set of the staged .so.
        VCA_PRODUCTION=1 sh "$repo/probes/bridge/android.sh" "$tmp/jniLibs"
        cp "$tmp/jniLibs/arm64-v8a/libvehicoule_blood.so" "$dist_android/libvehicoule_blood.so"
        cp "$tmp/jniLibs/arm64-v8a/libvehicoule_owner.so" "$dist_android/libvehicoule_owner.so"
    )
    echo "ok: built $dist_android/libvehicoule_blood.so and $dist_android/libvehicoule_owner.so"
}

case "$target" in
    providers-macos)
        build_providers_macos
        run_provider_dart_test
        ;;
    providers-android)
        build_providers_android
        ;;
    macos)
        build_providers_macos
        build_bridge_macos
        run_provider_dart_test
        ;;
    android)
        build_providers_android
        build_bridge_android
        ;;
    all)
        build_providers_macos
        build_bridge_macos
        run_provider_dart_test
        build_providers_android
        build_bridge_android
        ;;
esac
