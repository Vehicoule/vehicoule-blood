// The probe loads only the reference adapter built beside this executable.
// Keep it loaded for the process lifetime, including Rust thread-local teardown.
#include <dlfcn.h>
#include <stdint.h>
typedef int64_t (*invoke_fn)(const uint8_t *, uint64_t, uint8_t *, uint64_t);

int64_t read_fixture(const uint8_t *input, uint64_t len, uint8_t *out, uint64_t capacity) {
    static invoke_fn invoke;
    if (!invoke) {
        void *lib = dlopen("@executable_path/libprovider_host_probe.dylib", RTLD_LOCAL | RTLD_NOW);
        if (!lib) return -5;
        invoke = (invoke_fn)dlsym(lib, "fixture_invoke");
        if (!invoke) return -6;
    }
    return invoke(input, len, out, capacity);
}
