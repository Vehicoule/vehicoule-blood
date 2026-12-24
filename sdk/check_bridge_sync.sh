#!/bin/sh
# Check or synchronize the vendored Dart bridge adapters against their
# canonical sources.
#
# Usage:
#   sh sdk/check_bridge_sync.sh [--check] [--flutter PATH]
#   sh sdk/check_bridge_sync.sh --write [--flutter PATH]
#
# PATH values may be absolute or relative to the repository root. The
# FLUTTER_BLOOD_DIR environment variable provides the same override for the
# Flutter app directory. DART selects the Dart executable; the local Flutter
# SDK is used as a fallback. The default mode never writes any Dart file.
#
# Adapters and their canonical sources:
#   client      probes/bridge/client.dart       -> lib/blood/blood_client.dart
#   wire        probes/bridge/wire.dart         -> lib/blood/blood_wire.dart
#   owner       probes/bridge/owner.dart        -> lib/blood/blood_owner.dart
#   shell_path  probes/bridge/shell_path.dart   -> lib/blood/blood_shell_path.dart
#   provider    sdk/provider_client.dart        -> lib/blood/blood_provider_client.dart
#
# The only import rewrite is in client: 'wire.dart' becomes
# 'blood_wire.dart' in the vendored copy. All other adapters import only
# dart: libraries and need no rewrite.
set -eu

usage() {
    cat <<'EOF'
Usage:
  sh sdk/check_bridge_sync.sh [--check] [--flutter PATH]
  sh sdk/check_bridge_sync.sh --write [--flutter PATH]

Compare canonical Dart formatting without changing files. --write explicitly
replaces each vendored copy with its canonical source formatted at page width
100, applying the documented import rewrites. PATH is the Flutter app
directory (the one containing lib/blood/). Environment overrides:
FLUTTER_BLOOD_DIR, DART.
EOF
}

fail() {
    printf 'error: %s\n' "$*" >&2
    exit 2
}

mode=
flutter_override=${FLUTTER_BLOOD_DIR:-}
dart_override=${DART:-}

while [ "$#" -gt 0 ]; do
    case "$1" in
        --check)
            [ -z "$mode" ] || fail '--check and --write are mutually exclusive'
            mode=check
            ;;
        --write)
            [ -z "$mode" ] || fail '--check and --write are mutually exclusive'
            mode=write
            ;;
        --flutter)
            [ "$#" -ge 2 ] || fail '--flutter requires a path'
            flutter_override=$2
            [ -n "$flutter_override" ] || fail '--flutter requires a non-empty path'
            shift
            ;;
        --flutter=*)
            flutter_override=${1#*=}
            [ -n "$flutter_override" ] || fail '--flutter requires a non-empty path'
            ;;
        --dart)
            [ "$#" -ge 2 ] || fail '--dart requires an executable'
            dart_override=$2
            [ -n "$dart_override" ] || fail '--dart requires a non-empty executable'
            shift
            ;;
        --dart=*)
            dart_override=${1#*=}
            [ -n "$dart_override" ] || fail '--dart requires a non-empty executable'
            ;;
        -h|--help)
            usage
            exit 0
            ;;
        *)
            fail "unknown argument: $1 (try --help)"
            ;;
    esac
    shift
done
mode=${mode:-check}

script_dir=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd -P) ||
    fail 'could not locate the script directory'
repo_root=$(CDPATH= cd -- "$script_dir/.." && pwd -P) ||
    fail 'could not locate the repository root'

resolve_repo_path() {
    case "$1" in
        /*) printf '%s\n' "$1" ;;
        *) printf '%s\n' "$repo_root/$1" ;;
    esac
}

flutter_dir=$(resolve_repo_path "${flutter_override:-../vehicoule/apps/flutter}")
vendored_dir="$flutter_dir/lib/blood"

if [ -n "$dart_override" ]; then
    dart_bin=$(command -v "$dart_override" 2>/dev/null) ||
        fail "Dart executable not found: $dart_override"
elif command -v dart >/dev/null 2>&1; then
    dart_bin=$(command -v dart)
else
    dart_bin=
    for candidate in "${HOME:-}/.local/flutter/bin/dart" /Users/btw/.local/flutter/bin/dart; do
        if [ -x "$candidate" ]; then
            dart_bin=$candidate
            break
        fi
    done
    [ -n "$dart_bin" ] ||
        fail 'dart not found on PATH or in the local Flutter SDK; set DART'
fi

tmp=$(mktemp -d "${TMPDIR:-/tmp}/check-bridge-sync.XXXXXX") ||
    fail 'could not create a temporary directory'

staged=
cleanup() {
    rc=$?
    trap - EXIT HUP INT TERM
    if [ -n "$staged" ]; then
        rm -f "$staged" || :
    fi
    rm -rf "$tmp" || :
    exit "$rc"
}
trap cleanup EXIT
trap 'exit 2' HUP INT TERM

# Adapter table: name|canonical_relative_path|vendored_filename|import_rewrites
# import_rewrites is a semicolon-separated list of from=to pairs applied to
# the vendored copy when generating (forward) and reversed when comparing.
# Only client.dart needs a rewrite: wire.dart -> blood_wire.dart.
cat >"$tmp/adapters.txt" <<'ADAPTERS'
client|probes/bridge/client.dart|blood_client.dart|wire.dart=blood_wire.dart
wire|probes/bridge/wire.dart|blood_wire.dart|
owner|probes/bridge/owner.dart|blood_owner.dart|
shell_path|probes/bridge/shell_path.dart|blood_shell_path.dart|
provider|sdk/provider_client.dart|blood_provider_client.dart|
ADAPTERS

# apply_rewrites DIRECTION FILE REWRITES
# DIRECTION=forward rewrites canonical imports to vendored names (write mode).
# DIRECTION=reverse rewrites vendored imports back to canonical names (check mode).
# Both import statements ('file.dart') and doc comment references ([file.dart])
# are rewritten.
apply_rewrites() {
    direction=$1
    file=$2
    rewrites=$3
    [ -n "$rewrites" ] || return 0
    old_ifs=$IFS
    IFS=';'
    for pair in $rewrites; do
        IFS=$old_ifs
        from=${pair%%=*}
        to=${pair#*=}
        if [ "$direction" = reverse ]; then
            swap=$from
            from=$to
            to=$swap
        fi
        pattern=$(printf '%s' "$from" | sed 's/[.]/[.]/g')
        sed -e "s|'$pattern'|'$to'|g" -e "s|\[$pattern\]|[$to]|g" "$file" > "$file.rewritten"
        mv "$file.rewritten" "$file"
        IFS=';'
    done
    IFS=$old_ifs
}

format_copy() {
    format_file=$1
    format_name=$2
    if ! "$dart_bin" format \
        --output=write \
        --show=none \
        --summary=none \
        --language-version=latest \
        --page-width=100 \
        --trailing-commas=automate \
        "$format_file" >"$tmp/$format_name.format.log" 2>&1; then
        cat "$tmp/$format_name.format.log" >&2
        fail "Dart could not format the $format_name copy"
    fi
}

drift_count=0

while IFS='|' read -r name canonical_rel vendored_file rewrites; do
    [ -n "$name" ] || continue
    canonical_path=$(resolve_repo_path "$canonical_rel")
    vendored_path="$vendored_dir/$vendored_file"

    [ -f "$canonical_path" ] || fail "canonical source not found: $canonical_path"
    [ -r "$canonical_path" ] || fail "canonical source is not readable: $canonical_path"
    [ -f "$vendored_path" ] || fail "vendored copy not found: $vendored_path"
    [ -r "$vendored_path" ] || fail "vendored copy is not readable: $vendored_path"

    canonical_dir=$(CDPATH= cd -- "$(dirname -- "$canonical_path")" && pwd -P) ||
        fail "could not resolve canonical directory: $canonical_path"
    vendored_dir_resolved=$(CDPATH= cd -- "$(dirname -- "$vendored_path")" && pwd -P) ||
        fail "could not resolve vendored directory: $vendored_path"
    canonical_path=$canonical_dir/$(basename -- "$canonical_path")
    vendored_path=$vendored_dir_resolved/$(basename -- "$vendored_path")
    [ "$canonical_path" != "$vendored_path" ] ||
        fail "canonical and vendored paths must differ for $name"
    if [ "$mode" = write ] && [ -L "$vendored_path" ]; then
        fail "refusing to replace a symlink: $vendored_path"
    fi

    # Snapshot both inputs. Only these disposable copies are ever formatted.
    cp "$canonical_path" "$tmp/$name.canonical.input.dart" ||
        fail "could not snapshot the canonical $name source"
    cp "$vendored_path" "$tmp/$name.vendored.input.dart" ||
        fail "could not snapshot the vendored $name copy"
    cp "$tmp/$name.canonical.input.dart" "$tmp/$name.canonical.dart" ||
        fail "could not stage the canonical $name copy"
    cp "$tmp/$name.vendored.input.dart" "$tmp/$name.vendored.dart" ||
        fail "could not stage the vendored $name copy"

    format_copy "$tmp/$name.canonical.dart" "$name.canonical"
    format_copy "$tmp/$name.vendored.dart" "$name.vendored"

    # Reverse-normalize vendored imports back to canonical names so the
    # comparison is purely about code content, not file naming.
    apply_rewrites reverse "$tmp/$name.vendored.dart" "$rewrites"

    # Verify neither input changed during formatting.
    if ! cmp -s "$canonical_path" "$tmp/$name.canonical.input.dart" ||
       ! cmp -s "$vendored_path" "$tmp/$name.vendored.input.dart"; then
        fail "$name inputs changed during the run; refusing a stale result"
    fi

    if [ "$mode" = check ]; then
        if cmp -s "$tmp/$name.canonical.dart" "$tmp/$name.vendored.dart"; then
            printf 'ok: %s matches after canonical formatting\n' "$name"
        else
            printf 'error: %s drift detected after canonical Dart formatting\n' "$name" >&2
            printf 'canonical: %s\nvendored:  %s\n' "$canonical_path" "$vendored_path" >&2
            diff -u "$tmp/$name.canonical.dart" "$tmp/$name.vendored.dart" >&2 || :
            drift_count=$((drift_count + 1))
        fi
        continue
    fi

    # Write mode: generate the vendored file from the canonical snapshot.
    # Apply forward import rewrites to the formatted canonical copy.
    cp "$tmp/$name.canonical.dart" "$tmp/$name.generate.dart" ||
        fail "could not stage the $name generation copy"
    apply_rewrites forward "$tmp/$name.generate.dart" "$rewrites"

    if cmp -s "$vendored_path" "$tmp/$name.generate.dart"; then
        printf 'ok: %s is already the page-width-100 canonical copy\n' "$name"
        continue
    fi
    # Re-verify inputs before writing.
    if ! cmp -s "$canonical_path" "$tmp/$name.canonical.input.dart" ||
       ! cmp -s "$vendored_path" "$tmp/$name.vendored.input.dart"; then
        fail "$name inputs changed before writing; no target was replaced"
    fi
    [ ! -L "$vendored_path" ] || fail "refusing to replace a symlink: $vendored_path"

    staged=$(mktemp "$vendored_dir_resolved/.$vendored_file.sync.XXXXXX") ||
        fail "could not create a staging file in $vendored_dir_resolved"
    cp -p "$vendored_path" "$staged" || fail 'could not preserve target file metadata'
    cat "$tmp/$name.generate.dart" >"$staged" || fail "could not stage the $name client"
    cmp -s "$staged" "$tmp/$name.generate.dart" || fail "staged $name verification failed"

    # Final check before atomic replace.
    if ! cmp -s "$canonical_path" "$tmp/$name.canonical.input.dart" ||
       ! cmp -s "$vendored_path" "$tmp/$name.vendored.input.dart"; then
        fail "$name inputs changed during staging; no target was replaced"
    fi
    [ ! -L "$vendored_path" ] || fail "refusing to replace a symlink: $vendored_path"
    mv -f "$staged" "$vendored_path" || fail "could not atomically replace the $name copy"
    staged=
    cmp -s "$vendored_path" "$tmp/$name.generate.dart" || fail "post-write $name verification failed"
    printf 'ok: wrote %s from %s at page width 100\n' "$vendored_path" "$canonical_path"
done <"$tmp/adapters.txt"

if [ "$mode" = check ] && [ "$drift_count" -gt 0 ]; then
    printf 'error: %d adapter(s) have drifted from their canonical sources\n' "$drift_count" >&2
    exit 1
fi
