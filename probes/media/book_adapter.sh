#!/bin/sh
# Builds the macOS book adapter dylib and verifies it against real temp files.
# Usage: book_adapter.sh OUTPUT_DYLIB
# Compiles book_adapter.swift as a dylib at OUTPUT_DYLIB, then dlopens it from
# a C harness and checks: fixture creation in an empty directory, resume at
# the correct UTF-8 offset and at changed offsets, PDF page resume, rejection
# of non-empty directories and missing files. No UI, no network.
set -eu
cd "$(dirname "$0")"

[ "$(uname -s)" = Darwin ] || { echo "book adapter requires macOS" >&2; exit 1; }

[ $# -eq 1 ] || { echo "usage: $0 OUTPUT_DYLIB" >&2; exit 1; }
out="$1"

swiftc -O -D MEDIA_ADAPTER -emit-library books.swift -o "$out" book_adapter.swift

test_dir=$(mktemp -d)
trap 'rm -rf "$test_dir"' EXIT

cat > "$test_dir/test.c" <<'EOF'
#include <dlfcn.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <unistd.h>

typedef int64_t (*fixture_fn)(const uint8_t *, uint64_t);
typedef int64_t (*resume_fn)(const uint8_t *, uint64_t, uint64_t, uint64_t);

static int failures = 0;

#define CHECK(cond, msg) do { \
    if (!(cond)) { fprintf(stderr, "FAIL: %s\n", msg); failures++; } \
    else { printf("ok: %s\n", msg); } \
} while (0)

static void cleanup(const char *dir) {
    char cmd[512];
    snprintf(cmd, sizeof(cmd), "rm -rf '%s'", dir);
    system(cmd);
}

int main(int argc, char **argv) {
    if (argc != 2) { fprintf(stderr, "usage: %s DYLIB\n", argv[0]); return 1; }
    void *lib = dlopen(argv[1], RTLD_LOCAL | RTLD_NOW);
    if (!lib) { fprintf(stderr, "dlopen: %s\n", dlerror()); return 1; }
    fixture_fn fixture = (fixture_fn)dlsym(lib, "vc_book_fixture");
    resume_fn resume = (resume_fn)dlsym(lib, "vc_book_resume");
    if (!fixture || !resume) { fprintf(stderr, "dlsym failed\n"); return 1; }

    char path[512];
    struct stat st;

    // --- Fixture in an empty directory ---
    char dir1[] = "/tmp/vc_book_test_XXXXXX";
    if (!mkdtemp(dir1)) { perror("mkdtemp"); return 1; }
    int64_t anchor = fixture((const uint8_t *)dir1, strlen(dir1));
    CHECK(anchor >= 0, "fixture returns non-negative anchor offset");

    snprintf(path, sizeof(path), "%s/book.txt", dir1);
    CHECK(stat(path, &st) == 0, "book.txt created");
    snprintf(path, sizeof(path), "%s/book.pdf", dir1);
    CHECK(stat(path, &st) == 0, "book.pdf created");

    // --- Resume kind 0 at the correct offset ---
    int64_t r = resume((const uint8_t *)dir1, strlen(dir1), 0, (uint64_t)anchor);
    CHECK(r == 0, "resume kind 0 at correct offset returns 0");

    // --- Resume kind 0 at changed offsets ---
    r = resume((const uint8_t *)dir1, strlen(dir1), 0, (uint64_t)(anchor + 1));
    CHECK(r < 0, "resume kind 0 at offset+1 returns negative");
    r = resume((const uint8_t *)dir1, strlen(dir1), 0, (uint64_t)(anchor - 1));
    CHECK(r < 0, "resume kind 0 at offset-1 returns negative");
    r = resume((const uint8_t *)dir1, strlen(dir1), 0, 0);
    CHECK(r < 0, "resume kind 0 at offset 0 returns negative");

    // --- Resume kind 1 at page 1 ---
    r = resume((const uint8_t *)dir1, strlen(dir1), 1, 1);
    CHECK(r == 0, "resume kind 1 at page 1 returns 0");

    // --- Resume kind 1 at invalid page ---
    r = resume((const uint8_t *)dir1, strlen(dir1), 1, 9999);
    CHECK(r < 0, "resume kind 1 at page 9999 returns negative");
    CHECK(resume((const uint8_t *)dir1, strlen(dir1), 0, UINT64_MAX) < 0, "oversized offset rejected");
    CHECK(resume((const uint8_t *)dir1, strlen(dir1), 1, UINT64_MAX) < 0, "oversized page rejected");

    // --- Resume with invalid kind ---
    r = resume((const uint8_t *)dir1, strlen(dir1), 99, 0);
    CHECK(r < 0, "resume with invalid kind returns negative");

    // --- Fixture in a non-empty directory must fail ---
    char dir2[] = "/tmp/vc_book_test_XXXXXX";
    if (!mkdtemp(dir2)) { perror("mkdtemp"); return 1; }
    snprintf(path, sizeof(path), "%s/existing.txt", dir2);
    FILE *f = fopen(path, "w");
    if (f) { fputs("x", f); fclose(f); }
    int64_t r2 = fixture((const uint8_t *)dir2, strlen(dir2));
    CHECK(r2 < 0, "fixture in non-empty dir returns negative");

    // --- Resume in an empty directory must fail ---
    char dir3[] = "/tmp/vc_book_test_XXXXXX";
    if (!mkdtemp(dir3)) { perror("mkdtemp"); return 1; }
    r = resume((const uint8_t *)dir3, strlen(dir3), 0, 0);
    CHECK(r < 0, "resume kind 0 in empty dir returns negative");
    r = resume((const uint8_t *)dir3, strlen(dir3), 1, 0);
    CHECK(r < 0, "resume kind 1 in empty dir returns negative");

    // --- Changed content: corrupt book.txt, old offset must fail ---
    snprintf(path, sizeof(path), "%s/book.txt", dir1);
    FILE *fp = fopen(path, "r+");
    if (fp) {
        int c = fgetc(fp);
        rewind(fp);
        fputc(c == 'A' ? 'B' : 'A', fp);
        fclose(fp);
        r = resume((const uint8_t *)dir1, strlen(dir1), 0, (uint64_t)anchor);
        CHECK(r < 0, "resume kind 0 after content corruption returns negative");
    } else {
        CHECK(0, "cannot open book.txt for corruption test");
    }

    // --- Null and zero-length inputs ---
    r = fixture(NULL, 0);
    CHECK(r < 0, "fixture with NULL pointer returns negative");
    r = resume(NULL, 0, 0, 0);
    CHECK(r < 0, "resume with NULL pointer returns negative");

    cleanup(dir1);
    cleanup(dir2);
    cleanup(dir3);

    if (failures == 0) {
        printf("PASS book adapter: fixture, resume at correct and changed offsets, PDF page, rejection cases\n");
        return 0;
    }
    fprintf(stderr, "FAIL: %d checks failed\n", failures);
    return 1;
}
EOF

cc -O -o "$test_dir/test" "$test_dir/test.c" -ldl
timer=$(command -v gtimeout || command -v timeout)
"$timer" -k 5 60 "$test_dir/test" "$out"
