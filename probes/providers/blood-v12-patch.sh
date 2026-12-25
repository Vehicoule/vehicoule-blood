#!/bin/sh
# blood-v12-patch.sh — Opt-in Blood v1.2 plugin embedding for the provider host probe.
#
# Runs strictly inside the scratch build dir ($root) created by pinned.sh and
# passed from android.sh / sdk/build.sh. Stages the Blood-built ytm.wasm (v1.2,
# catalog-explore) and lrclib.wasm with ephemeral dev keys via stage.mjs, copies
# the dev-signed catalog into the scratch archive, and patches the Rust sources
# (CONTRACT_MINOR, preflight limits, MAX_OUTPUT_BYTES, trust_dir isolation).
#
# Usage: blood-v12-patch.sh <scratch_root>
#
# NEVER touches the real vehicule-plugins/ or vehicule/ repos — only the
# scratch copy under $root. Fails loudly if any sed patch does not match.

set -eu

fail() { echo "error: $*" >&2; exit 1; }

root=${1:-}
[ -n "$root" ] || fail "usage: blood-v12-patch.sh <scratch_root>"
[ -d "$root" ] || fail "scratch root not found: $root"

here=$(cd "$(dirname "$0")" && pwd)
BLOOD_PLUGINS_REPO="${BLOOD_PLUGINS_REPO:-$here/../../../vehicoule-plugins-blood}"
STAGE_MJS="$BLOOD_PLUGINS_REPO/catalog/stage.mjs"
YTM_WASM="$BLOOD_PLUGINS_REPO/plugins/ytm/ytm.wasm"
LRCLIB_WASM="$BLOOD_PLUGINS_REPO/plugins/lrclib/lrclib.wasm"

[ -f "$STAGE_MJS" ] || fail "stage.mjs not found: $STAGE_MJS"
[ -f "$YTM_WASM" ] || fail "ytm.wasm not found: $YTM_WASM (run plugins/ytm/build.sh first)"
[ -f "$LRCLIB_WASM" ] || fail "lrclib.wasm not found: $LRCLIB_WASM (run plugins/lrclib/build.sh first)"
command -v node >/dev/null 2>&1 || fail "node not found on PATH"

# ---- Scratch paths -----------------------------------------------------------

catalog_dir="$root/vehicoule-plugins/catalog"
contract_lib="$root/vehicoule-plugins/crates/vehicoule-contract/src/lib.rs"
trust_lib="$root/vehicoule-plugins/crates/vehicoule-trust/src/lib.rs"
preflight_rs="$root/vehicoule/crates/vehicoule-plugins-host/src/preflight.rs"
host_lib="$root/blood/probes/providers/host/src/lib.rs"
host_sdk_ffi="$root/blood/probes/providers/host/src/sdk_ffi.rs"

[ -d "$catalog_dir" ] || fail "scratch catalog dir missing: $catalog_dir"
[ -f "$contract_lib" ] || fail "scratch contract lib.rs missing: $contract_lib"
[ -f "$trust_lib" ] || fail "scratch trust lib.rs missing: $trust_lib"
[ -f "$preflight_rs" ] || fail "scratch preflight.rs missing: $preflight_rs"
[ -f "$host_lib" ] || fail "scratch host lib.rs missing: $host_lib"
[ -f "$host_sdk_ffi" ] || fail "scratch host sdk_ffi.rs missing: $host_sdk_ffi"

# ---- Step 1: Stage & dev-sign Blood WASM plugins with ephemeral keys ---------

scratch=$(mktemp -d)
trap 'rm -rf "$scratch"' EXIT
trap 'exit 1' HUP INT TERM
stage_dir="$scratch/stage"
catalog_out="$scratch/catalog"
mkdir "$stage_dir" "$catalog_out" "$scratch/signing"

# Subset-check allowlist: WASM imports must be <= this set (preflight.rs L117).
IMPORTS="extism:host/env/alloc,extism:host/env/free,extism:host/env/length,extism:host/env/length_unsafe,extism:host/env/load_u8,extism:host/env/load_u64,extism:host/env/store_u8,extism:host/env/store_u64,extism:host/env/input_length,extism:host/env/input_load_u8,extism:host/env/input_load_u64,extism:host/env/output_set,extism:host/env/error_set,extism:host/env/http_request,extism:host/env/http_status_code,extism:host/env/http_headers"

# YTM allowlist mirrors the production catalog/index.json (read-only reference).
YTM_ALLOWLIST="*.youtube.com,*.googlevideo.com,lh3.googleusercontent.com,yt3.googleusercontent.com,yt3.ggpht.com,*.ytimg.com"

echo "blood-v12-patch: staging org.vehicoule.ytm@0.5.0 (contract 1.2, catalog-explore)..."
node "$STAGE_MJS" stage \
    --wasm "$YTM_WASM" \
    --out "$stage_dir" \
    --id org.vehicoule.ytm \
    --name "YouTube Music" \
    --version 0.5.0 \
    --contract-version 1.2 \
    --min-host-version 0.1.0 \
    --universes music \
    --capabilities search,candidates,resolve-stream,lyrics-search,catalog,catalog-explore \
    --allowlist "$YTM_ALLOWLIST" \
    --required-host-imports "$IMPORTS"

echo "blood-v12-patch: staging org.vehicoule.lrclib@0.3.1 (contract 1.0)..."
node "$STAGE_MJS" stage \
    --wasm "$LRCLIB_WASM" \
    --out "$stage_dir" \
    --id org.vehicoule.lrclib \
    --name "LRCLIB Lyrics" \
    --version 0.3.1 \
    --contract-version 1.0 \
    --min-host-version 0.1.0 \
    --universes music \
    --capabilities lyrics \
    --allowlist lrclib.net \
    --required-host-imports "$IMPORTS"

echo "blood-v12-patch: dev-signing combined catalog (ephemeral keys in mktemp)..."
TMPDIR="$scratch/signing" node "$STAGE_MJS" dev-sign \
    --stage "$stage_dir" \
    --out "$catalog_out" \
    --repository vehicule-plugins-blood \
    --channel dev \
    --expires-days 30 \
    --revision 1

echo "blood-v12-patch: verifying dev-signed catalog..."
node "$STAGE_MJS" verify --catalog "$catalog_out"

# ---- Step 2: Copy dev-signed catalog + Blood WASM into scratch ---------------

cp "$catalog_out/trust-anchor.json" "$catalog_dir/trust-anchor.json"
cp "$catalog_out/keys.json" "$catalog_dir/keys.json"
cp "$catalog_out/index.json" "$catalog_dir/index.json"
mkdir -p "$catalog_dir/root"
cp "$catalog_out/root/1.keys.json" "$catalog_dir/root/1.keys.json"
cp "$catalog_out/dist/org.vehicoule.ytm-0.5.0.wasm" "$catalog_dir/dist/org.vehicoule.ytm-0.5.0.wasm"
cp "$catalog_out/dist/org.vehicoule.lrclib-0.3.1.wasm" "$catalog_dir/dist/org.vehicoule.lrclib-0.3.1.wasm"
echo "blood-v12-patch: copied dev-signed catalog + Blood WASM into scratch"

# ---- Step 3: Patch Rust sources inside scratch (fail loudly on no-match) -----

# patch_str <file> <old> <new> <desc>
# Replaces the first occurrence of <old> (fixed-string substring) with <new>.
# Fails loudly if <old> is not found or the replacement is a no-op.
patch_str() {
    file=$1 old=$2 new=$3 desc=$4
    grep -qF "$old" "$file" || fail "patch target not found in $file: $desc"
    python3 - "$file" "$old" "$new" <<'PYEOF'
import sys
path, old, new = sys.argv[1], sys.argv[2], sys.argv[3]
with open(path, 'r') as f:
    content = f.read()
if old not in content:
    print(f"error: old string not found in {path}", file=sys.stderr)
    sys.exit(1)
content = content.replace(old, new, 1)
with open(path, 'w') as f:
    f.write(content)
PYEOF
    [ $? -eq 0 ] || fail "python3 patch failed on $file: $desc"
    grep -qF "$new" "$file" || fail "patch verification failed on $file: $desc"
    echo "  patched: $desc"
}

# 3a. CONTRACT_MINOR 1 -> 2 (vehicoule-contract)
patch_str "$contract_lib" \
    "pub const CONTRACT_MINOR: u32 = 1;" \
    "pub const CONTRACT_MINOR: u32 = 2;" \
    "CONTRACT_MINOR 1->2"

# 3a.1. Add catalog-explore to CAPABILITIES (vehicoule-trust)
# The pinned crate's CAPABILITIES list predates wire 1.2; without this patch
# verify_catalog rejects any index entry carrying catalog-explore.
patch_str "$trust_lib" \
    '"lyrics-search",
    "catalog",
];' \
    '"lyrics-search",
    "catalog",
    "catalog-explore",
];' \
    "CAPABILITIES += catalog-explore"

# 3b. preflight.rs: max_http_response_bytes 2 MiB -> 4 MiB
patch_str "$preflight_rs" \
    "max_http_response_bytes: 2 * 1024 * 1024," \
    "max_http_response_bytes: 4 * 1024 * 1024," \
    "max_http_response_bytes 2MiB->4MiB"

# 3c. preflight.rs: max_http_calls 12 -> 24
patch_str "$preflight_rs" \
    "max_http_calls: 12," \
    "max_http_calls: 24," \
    "max_http_calls 12->24"

# The dev Blood JSON cursor revisits nested shelves. Keep a finite budget
# for large collection pages and leave the published runtime unchanged.
patch_str "$preflight_rs" \
    "default_fuel: 250_000_000," \
    "default_fuel: 1_000_000_000," \
    "dev Wasm fuel 250M->1B"

# 3d. host lib.rs: MAX_OUTPUT_BYTES 1 MiB -> 4 MiB
patch_str "$host_lib" \
    "const MAX_OUTPUT_BYTES: u64 = 1_048_576;" \
    "const MAX_OUTPUT_BYTES: u64 = 4_194_304;" \
    "MAX_OUTPUT_BYTES 1MiB->4MiB"

# 3e. host lib.rs: update include_bytes! WASM paths to Blood versions
patch_str "$host_lib" \
    'org.vehicoule.lrclib-0.3.0.wasm' \
    'org.vehicoule.lrclib-0.3.1.wasm' \
    "lrclib wasm path 0.3.0->0.3.1"

patch_str "$host_lib" \
    'org.vehicoule.ytm-0.4.1.wasm' \
    'org.vehicoule.ytm-0.5.0.wasm' \
    "ytm wasm path 0.4.1->0.5.0"

# 3f. sdk_ffi.rs: trust_dir isolation — append .join("blood-v12") in open_session_impl.
# This keeps Blood v1.2 session state in a subdirectory so existing Rust-plugin
# *.installed.json / *.trust.json files in the parent stay untouched (no pm clear).
patch_str "$host_sdk_ffi" \
    'fn open_session_impl(trust_dir: Option<PathBuf>, live_mode: bool) -> Result<SdkSession, String> {' \
    'fn open_session_impl(trust_dir: Option<PathBuf>, live_mode: bool) -> Result<SdkSession, String> {
    // Blood v1.2 isolation: keep Blood session trust state in a subdirectory
    // so existing Rust-plugin *.installed.json / *.trust.json files stay untouched.
    let trust_dir = trust_dir.map(|dir| dir.join("blood-v12"));' \
    "trust_dir blood-v12 isolation in open_session_impl"

echo "blood-v12-patch: all patches applied successfully"
