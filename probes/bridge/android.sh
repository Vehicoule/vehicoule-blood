#!/bin/sh
# Cross-builds the Blood bridge cdylib for Android (arm64, API 28+) with the
# pinned Blood 0.0.22 toolchain and a pinned local NDK, then checks the
# exported ABI of the result. No device or emulator is involved; the .so is
# inspected on the host only. Temp files are cleaned up.
#
# Production SDK builds (sdk/build.sh) set VCA_PRODUCTION=1 in the environment
# to compile the diagnostic test hooks vca_set_gate/vca_pending out of the
# owner library; the post-build symbol check below then requires them to be
# absent. Probe and Flutter acceptance builds keep the default, which exports
# and requires them.
#
# Blood 0.0.22 accepts exactly one Android target: aarch64-linux-android
# (aliases android-arm64, aarch64-unknown-linux-android28), fixed at API 28.
# staticlib is not supported for Android, and 32-bit arm targets are refused.
# The NDK clang must be r28 or newer: r27 rejects Blood's LLVM IR
# (use of undefined value '@llvm.fshr.i64').
set -eu
# With an output directory, stage both libraries for a debug jniLibs source set.
if [ "$#" -gt 1 ]; then echo "usage: $0 [new-jniLibs-directory]" >&2; exit 2; fi
stage=
if [ "$#" = 1 ]; then
    case "$1" in
        /*) stage=$1 ;;
        *) stage=$PWD/$1 ;;
    esac
    if [ -e "$stage" ]; then echo "output already exists: $stage" >&2; exit 1; fi
fi
cd "$(dirname "$0")"
out=$(mktemp -d)
trap 'rm -rf "$out"' EXIT

# Pinned NDK. ANDROID_NDK_HOME wins when set; otherwise use the pinned
# version under the standard SDK directory. Blood also scans that directory
# on its own, but pinning here keeps the llvm-nm/llvm-readelf used for the
# ABI check on the same toolchain as the build.
ndk_pinned="$HOME/Library/Android/sdk/ndk/30.0.16248370"
if [ -z "${ANDROID_NDK_HOME:-}" ]; then
    if [ ! -d "$ndk_pinned" ]; then
        echo "error: pinned NDK not found at $ndk_pinned" >&2
        echo "install it or set ANDROID_NDK_HOME to an NDK r28+ directory" >&2
        exit 1
    fi
    ANDROID_NDK_HOME=$ndk_pinned
    export ANDROID_NDK_HOME
fi
ndk_bin="$ANDROID_NDK_HOME/toolchains/llvm/prebuilt/darwin-x86_64/bin"
nm_bin="${LLVM_NM:-$ndk_bin/llvm-nm}"
readelf_bin="${LLVM_READELF:-$ndk_bin/llvm-readelf}"
if [ ! -x "$nm_bin" ] || [ ! -x "$readelf_bin" ]; then
    echo "error: no llvm-nm/llvm-readelf under $ndk_bin" >&2
    echo "ANDROID_NDK_HOME must point at a complete NDK r28+ directory" >&2
    exit 1
fi

blood build bridgeprobe.open_session --emit cdylib --emit-header "$out/probe.h" \
    --target aarch64-linux-android -o "$out/libvehicoule_blood.so"

# ABI check 1: the artifact is an arm64 ELF shared object linked against
# bionic (libc.so / libdl.so with the LIBC symbol version).
"$readelf_bin" -h "$out/libvehicoule_blood.so" > "$out/header.txt"
grep -q 'Class:.*ELF64' "$out/header.txt"
grep -q 'Type:.*DYN' "$out/header.txt"
grep -q 'Machine:.*AArch64' "$out/header.txt"
"$readelf_bin" -d "$out/libvehicoule_blood.so" > "$out/dynamic.txt"
grep -q 'Shared library: \[libc.so\]' "$out/dynamic.txt"
grep -q 'Shared library: \[libdl.so\]' "$out/dynamic.txt"

# ABI check 2: the dynamic symbol table exports exactly the sixteen probe
# entry points plus the five cdylib runtime helpers declared in probe.h,
# and nothing else.
"$nm_bin" -D --defined-only "$out/libvehicoule_blood.so" > "$out/symbols.txt"
expected="blood_cdylib_last_trap blood_last_trap_code blood_last_trap_msg blood_thread_enter blood_thread_leave vc_app_open vc_close vc_favorite vc_open vc_snapshot vc_persistent_open vc_shell_open vc_wire_close vc_wire_open vc_wire_read vc_wire_replace_load vc_wire_send vc_wire_set_region vc_wire_set_provider_disabled vc_wire_device_check vc_wire_set_saved"
actual=$(awk '$2 == "T" { print $3 }' "$out/symbols.txt" | sort | tr '\n' ' ' | sed 's/ $//')
want=$(echo $expected | tr ' ' '\n' | sort | tr '\n' ' ' | sed 's/ $//')
if [ "$actual" != "$want" ]; then
    echo "error: exported ABI mismatch" >&2
    echo "expected: $want" >&2
    echo "actual:   $actual" >&2
    exit 1
fi

# ABI check 3: the generated header declares the sixteen probe entry points.
for sym in vc_app_open vc_open vc_favorite vc_close vc_snapshot vc_persistent_open vc_shell_open vc_wire_close vc_wire_open vc_wire_read vc_wire_replace_load vc_wire_send vc_wire_set_region vc_wire_set_provider_disabled vc_wire_device_check vc_wire_set_saved; do
    grep -q "extern .*$sym(" "$out/probe.h" || {
        echo "error: probe.h does not declare $sym" >&2
        exit 1
    }
done

# Link the native owner thread against the exact generated header and
# Android soname. No macOS loader paths may enter the staged dependency.
# VCA_PRODUCTION=1 (set by sdk/build.sh) compiles the diagnostic test hooks
# out of the owner library; the flag word-splits intentionally and stays
# empty for probe and acceptance builds.
owner="$out/libvehicoule_owner.so"
vca_production_flag=
if [ "${VCA_PRODUCTION:-0}" = "1" ]; then
    vca_production_flag=-DVCA_PRODUCTION=1
fi
"$ndk_bin/aarch64-linux-android28-clang" -shared -fPIC -std=c11 \
    -Wall -Wextra -Wpedantic -Werror $vca_production_flag -I"$out" async.c "$out/libvehicoule_blood.so" \
    -Wl,-z,defs,-soname,libvehicoule_owner.so -o "$owner"
"$readelf_bin" -d "$owner" > "$out/owner.txt"
grep -Fq 'Shared library: [libvehicoule_blood.so]' "$out/owner.txt"
"$nm_bin" -D --defined-only "$owner" > "$out/owner-symbols.txt"
# The required list covers every symbol the Dart WireOwner looks up
# (probes/bridge/owner.dart and the Flutter app's blood_owner.dart).
for sym in vca_start vca_favorite vca_stop vca_wire_start vca_shell_start vca_persistent_start vca_app_start vca_wire_send vca_wire_replace_load vca_wire_set_region vca_wire_set_provider_disabled vca_wire_device_check vca_wire_set_saved vca_release; do
    grep -q " T $sym$" "$out/owner-symbols.txt"
done
# Diagnostic hooks vca_set_gate/vca_pending stay exported for the probe and
# Flutter acceptance suites by default; production builds (VCA_PRODUCTION=1)
# compile them out and must not export them.
if [ "${VCA_PRODUCTION:-0}" = "1" ]; then
    for sym in vca_set_gate vca_pending; do
        if grep -q " T $sym$" "$out/owner-symbols.txt"; then
            echo "error: production owner library exports diagnostic $sym" >&2
            exit 1
        fi
    done
else
    for sym in vca_set_gate vca_pending; do
        grep -q " T $sym$" "$out/owner-symbols.txt" || {
            echo "error: probe owner library lost diagnostic hook $sym" >&2
            exit 1
        }
    done
fi
for lib in "$out/libvehicoule_blood.so" "$owner"; do
    "$readelf_bin" -lW "$lib" > "$out/loads.txt"
    awk '$1 == "LOAD" { count++; if ($NF != "0x4000") exit 1 } END { if (!count) exit 1 }' "$out/loads.txt"
done
if [ -n "$stage" ]; then
    mkdir "$stage"
    mkdir "$stage/arm64-v8a"
    cp "$out/libvehicoule_blood.so" "$owner" "$stage/arm64-v8a/"
fi

echo "ok: Android arm64 cdylib built and ABI checked ($actual)"
