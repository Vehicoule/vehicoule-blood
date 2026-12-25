#!/bin/sh
# Builds the audio adapter dylib and verifies it with a temporary native driver.
# Usage: sh audio_adapter.sh <output_dylib_path>
# The dylib exposes vc_audio_fixture and vc_audio_segment for a Blood driver.
# The temp C driver exercises fixture generation, exclusive creation, bounded
# segment verification, and error codes. No UI, no network. Temp files cleaned.
set -eu
cd "$(dirname "$0")"

[ "$(uname -s)" = Darwin ] || { echo "audio adapter requires macOS" >&2; exit 1; }

[ $# -eq 1 ] || { echo "usage: sh audio_adapter.sh <output_dylib_path>" >&2; exit 1; }
out_dylib="$1"

# Build the dylib.
swiftc -O -D MEDIA_ADAPTER -emit-library audio.swift -o "$out_dylib" audio_adapter.swift

# Build and run a temporary native driver against the dylib.
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT

cat > "$work/driver.c" <<'EOF'
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

extern int64_t vc_audio_fixture(const uint8_t *path, uint64_t path_len);
extern int64_t vc_audio_segment(const uint8_t *path, uint64_t path_len,
                                 uint64_t start_ms, uint64_t duration_ms);

#define ERR_NULL -1
#define ERR_OPEN -3
#define ERR_BOUNDS -5
#define ERR_EXISTS -7

static int failures = 0;

static void check(const char *name, int64_t got, int64_t want) {
    if (got != want) {
        fprintf(stderr, "FAIL %s: got %lld, want %lld\n", name, got, want);
        failures++;
    }
}

int main(void) {
    char dir[] = "/tmp/vc_audio_adapter_XXXXXX";
    if (!mkdtemp(dir)) { perror("mkdtemp"); return 1; }
    char path[4096];
    snprintf(path, sizeof(path), "%s/fixture.wav", dir);
    size_t plen = strlen(path);

    // Fixture generation succeeds on a fresh path.
    check("fixture fresh", vc_audio_fixture((const uint8_t *)path, plen), 0);
    // Exclusive: second generation on the same path is refused.
    check("fixture exclusive", vc_audio_fixture((const uint8_t *)path, plen), ERR_EXISTS);
    // Full 2s segment verifies and returns the absolute end in ms.
    check("segment full", vc_audio_segment((const uint8_t *)path, plen, 0, 2000), 2000);
    // Partial segment from the middle.
    check("segment partial", vc_audio_segment((const uint8_t *)path, plen, 500, 1000), 1500);
    // Tail segment.
    check("segment tail", vc_audio_segment((const uint8_t *)path, plen, 1000, 1000), 2000);
    // Range exceeding the file is rejected.
    check("segment bounds", vc_audio_segment((const uint8_t *)path, plen, 1500, 1000), ERR_BOUNDS);
    check("start overflow", vc_audio_segment((const uint8_t *)path, plen, UINT64_MAX, 1), ERR_BOUNDS);
    check("duration overflow", vc_audio_segment((const uint8_t *)path, plen, 1, UINT64_MAX), ERR_BOUNDS);
    // Zero duration is rejected.
    check("segment zero", vc_audio_segment((const uint8_t *)path, plen, 0, 0), ERR_BOUNDS);
    // Missing file.
    check("segment missing", vc_audio_segment((const uint8_t *)"/nonexistent/x.wav", 17, 0, 100), ERR_OPEN);
    // Null path with nonzero length.
    check("segment null", vc_audio_segment(NULL, 1, 0, 100), ERR_NULL);
    // Zero-length path.
    check("segment empty", vc_audio_segment((const uint8_t *)path, 0, 0, 100), ERR_NULL);

    unlink(path);
    rmdir(dir);
    if (failures > 0) { fprintf(stderr, "FAIL: %d checks failed\n", failures); return 1; }
    printf("PASS: dylib adapter verified (fixture, exclusive, segments, bounds, errors)\n");
    return 0;
}
EOF

clang -O -o "$work/driver" "$work/driver.c" "$out_dylib" \
    -Wl,-rpath,"$(dirname "$out_dylib")"

timer=$(command -v gtimeout || command -v timeout) || {
    echo "Install timeout or gtimeout" >&2
    exit 1
}
"$timer" -k 5 60 "$work/driver"
