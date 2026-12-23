// The probe loads only the reference adapter built beside this executable.
// Keep it loaded for the process lifetime, including Rust thread-local teardown.
#include <dlfcn.h>
#include <stdint.h>
typedef int64_t (*invoke_fn)(const uint8_t *, uint64_t, uint8_t *, uint64_t);

int64_t read_fixture(const uint8_t *input, uint64_t len, uint8_t *out, uint64_t capacity) {
    static _Thread_local invoke_fn invoke;
    if (!invoke) {
#ifdef __ANDROID__
        const char *path = "libprovider_host_probe.so";
#else
        const char *path = "@executable_path/libprovider_host_probe.dylib";
#endif
        void *lib = dlopen(path, RTLD_LOCAL | RTLD_NOW);
        if (!lib) return -5;
        invoke = (invoke_fn)dlsym(lib, "fixture_invoke");
        if (!invoke) return -6;
    }
    return invoke(input, len, out, capacity);
}

#ifndef __ANDROID__
#include <stdlib.h>
#include <string.h>
#endif

int64_t live_enabled(void) {
#ifdef __ANDROID__
    return 0;
#else
    const char *mode = getenv("VEHICOULE_PROVIDER_MODE");
    if (mode && strcmp(mode, "live-ytm") == 0) return 2;
    return mode && strcmp(mode, "live-lyrics") == 0;
#endif
}
