#!/bin/sh
# Check or synchronize the SDK and Flutter provider clients.
#
# Usage:
#   sh sdk/check_provider_sync.sh [--check] [--sdk PATH] [--flutter PATH]
#   sh sdk/check_provider_sync.sh --write [--sdk PATH] [--flutter PATH]
#
# PATH values may be absolute or relative to the repository root. The
# SDK_PROVIDER_CLIENT and FLUTTER_PROVIDER_CLIENT environment variables provide
# the same overrides. DART selects the Dart executable; the local Flutter SDK
# is used as a fallback. The default mode never writes either Dart file.
set -eu

usage() {
    cat <<'EOF'
Usage:
  sh sdk/check_provider_sync.sh [--check] [--sdk PATH] [--flutter PATH]
  sh sdk/check_provider_sync.sh --write [--sdk PATH] [--flutter PATH]

Compare canonical Dart formatting without changing files. --write explicitly
replaces the Flutter copy with the SDK copy formatted at page width 100.
PATH values are absolute or relative to the repository root.
Environment overrides: SDK_PROVIDER_CLIENT, FLUTTER_PROVIDER_CLIENT, DART.
EOF
}

fail() {
    printf 'error: %s\n' "$*" >&2
    exit 2
}

mode=
sdk_override=${SDK_PROVIDER_CLIENT:-}
flutter_override=${FLUTTER_PROVIDER_CLIENT:-}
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
        --sdk)
            [ "$#" -ge 2 ] || fail '--sdk requires a path'
            sdk_override=$2
            [ -n "$sdk_override" ] || fail '--sdk requires a non-empty path'
            shift
            ;;
        --sdk=*)
            sdk_override=${1#*=}
            [ -n "$sdk_override" ] || fail '--sdk requires a non-empty path'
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

sdk_path=$(resolve_repo_path "${sdk_override:-sdk/provider_client.dart}")
flutter_path=$(resolve_repo_path "${flutter_override:-../vehicoule/apps/flutter/lib/blood/blood_provider_client.dart}")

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

[ -f "$sdk_path" ] || fail "SDK provider client not found: $sdk_path"
[ -r "$sdk_path" ] || fail "SDK provider client is not readable: $sdk_path"
[ -f "$flutter_path" ] || fail "Flutter provider client not found: $flutter_path"
[ -r "$flutter_path" ] || fail "Flutter provider client is not readable: $flutter_path"

sdk_dir=$(CDPATH= cd -- "$(dirname -- "$sdk_path")" && pwd -P) ||
    fail "could not resolve SDK directory: $sdk_path"
flutter_dir=$(CDPATH= cd -- "$(dirname -- "$flutter_path")" && pwd -P) ||
    fail "could not resolve Flutter directory: $flutter_path"
sdk_path=$sdk_dir/$(basename -- "$sdk_path")
flutter_path=$flutter_dir/$(basename -- "$flutter_path")
[ "$sdk_path" != "$flutter_path" ] || fail 'SDK and Flutter paths must be different'
if [ "$mode" = write ] && [ -L "$flutter_path" ]; then
    fail "refusing to replace a symlink: $flutter_path"
fi

tmp=$(mktemp -d "${TMPDIR:-/tmp}/check-provider-sync.XXXXXX") ||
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

# Snapshot both inputs. Only these disposable copies are ever formatted.
cp "$sdk_path" "$tmp/sdk.input.dart" || fail 'could not snapshot the SDK client'
cp "$flutter_path" "$tmp/flutter.input.dart" || fail 'could not snapshot the Flutter client'
cp "$tmp/sdk.input.dart" "$tmp/sdk.canonical.dart" || fail 'could not stage the SDK copy'
cp "$tmp/flutter.input.dart" "$tmp/flutter.canonical.dart" || fail 'could not stage the Flutter copy'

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
        fail "Dart could not format the $format_name provider client copy"
    fi
}

format_copy "$tmp/sdk.canonical.dart" sdk
format_copy "$tmp/flutter.canonical.dart" flutter

inputs_unchanged() {
    cmp -s "$sdk_path" "$tmp/sdk.input.dart" &&
        cmp -s "$flutter_path" "$tmp/flutter.input.dart"
}

if ! inputs_unchanged; then
    fail 'provider client inputs changed during the run; refusing a stale result'
fi

if [ "$mode" = check ]; then
    if cmp -s "$tmp/sdk.canonical.dart" "$tmp/flutter.canonical.dart"; then
        printf 'ok: provider clients match after canonical Dart formatting (page width 100)\n'
        exit 0
    fi
    printf 'error: provider client drift detected after canonical Dart formatting\n' >&2
    printf 'SDK:     %s\nFlutter: %s\n' "$sdk_path" "$flutter_path" >&2
    diff -u "$tmp/sdk.canonical.dart" "$tmp/flutter.canonical.dart" >&2 || :
    exit 1
fi

# Write mode is explicit and always generates the Flutter file from the SDK
# snapshot, even when the canonical comparison found only style differences.
if cmp -s "$flutter_path" "$tmp/sdk.canonical.dart"; then
    printf 'ok: Flutter provider client is already the page-width-100 SDK copy\n'
    exit 0
fi
if ! inputs_unchanged; then
    fail 'provider client inputs changed before writing; no target was replaced'
fi
[ ! -L "$flutter_path" ] || fail "refusing to replace a symlink: $flutter_path"

staged=$(mktemp "$flutter_dir/.blood_provider_client.dart.sync.XXXXXX") ||
    fail "could not create a staging file in $flutter_dir"
cp -p "$flutter_path" "$staged" || fail 'could not preserve target file metadata'
cat "$tmp/sdk.canonical.dart" >"$staged" || fail 'could not stage the formatted SDK client'
cmp -s "$staged" "$tmp/sdk.canonical.dart" || fail 'staged client verification failed'

# Do not overwrite an edit made by another process while formatting/staging.
if ! inputs_unchanged; then
    fail 'provider client inputs changed during staging; no target was replaced'
fi
[ ! -L "$flutter_path" ] || fail "refusing to replace a symlink: $flutter_path"
mv -f "$staged" "$flutter_path" || fail 'could not atomically replace the Flutter client'
staged=
cmp -s "$flutter_path" "$tmp/sdk.canonical.dart" || fail 'post-write verification failed'
printf 'ok: wrote %s from %s at page width 100\n' "$flutter_path" "$sdk_path"
