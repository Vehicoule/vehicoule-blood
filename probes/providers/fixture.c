// The probe loads only the reference adapter built beside this executable.
// Keep it loaded for the process lifetime, including Rust thread-local teardown.
#include <dlfcn.h>
#include <stdint.h>
typedef int64_t (*lyrics_fn)(uint8_t *, uint64_t);

int64_t read_fixture(uint8_t *out, uint64_t capacity) {
    static lyrics_fn lyrics;
    if (!lyrics) {
        void *lib = dlopen("@executable_path/libprovider_host_probe.dylib", RTLD_LOCAL | RTLD_NOW);
        if (!lib) return -5;
        lyrics = (lyrics_fn)dlsym(lib, "fixture_lyrics");
        if (!lyrics) return -6;
    }
    return lyrics(out, capacity);
}
