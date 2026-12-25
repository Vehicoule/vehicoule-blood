#include <errno.h>
#include <stddef.h>
#include <dlfcn.h>
#include <stdint.h>
#include <string.h>
#include <sys/stat.h>

// Single-threaded test driver. Keep Swift modules loaded until process exit.
typedef int64_t (*create_fn)(const uint8_t *, uint64_t);
typedef int64_t (*read_fn)(const uint8_t *, uint64_t, uint64_t, uint64_t);
static void *audio, *books;

static void *symbol(void **handle, const char *path, const char *name) {
    if (!*handle) *handle = dlopen(path, RTLD_NOW | RTLD_LOCAL);
    return *handle ? dlsym(*handle, name) : NULL;
}

int64_t audio_create(const uint8_t *p, uint64_t len) {
    create_fn f = symbol(&audio, "@executable_path/audio.dylib", "vc_audio_fixture");
    return f ? f(p, len) : -100;
}
int64_t audio_read(const uint8_t *p, uint64_t len, uint64_t start, uint64_t duration) {
    read_fn f = symbol(&audio, "@executable_path/audio.dylib", "vc_audio_segment");
    return f ? f(p, len, start, duration) : -100;
}
int64_t book_create(const uint8_t *p, uint64_t len) {
    create_fn f = symbol(&books, "@executable_path/books.dylib", "vc_book_fixture");
    return f ? f(p, len) : -100;
}
int64_t book_read(const uint8_t *p, uint64_t len, uint64_t kind, uint64_t position) {
    read_fn f = symbol(&books, "@executable_path/books.dylib", "vc_book_resume");
    return f ? f(p, len, kind, position) : -100;
}
int64_t media_chmod(const uint8_t *p, uint64_t len, uint64_t mode) {
    if (!p || len == 0 || len >= 4096 || mode > 0777) return -1;
    if (memchr(p, 0, (size_t)len) != NULL) return -1;
    char buf[4096];
    memcpy(buf, p, (size_t)len);
    buf[len] = '\0';
    return chmod(buf, (mode_t)mode) == 0 ? 0 : -(int64_t)errno;
}
