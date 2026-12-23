// The probe loads only the reference adapter built beside this executable.
// Keep it loaded for the process lifetime, including Rust thread-local teardown.
#include <dlfcn.h>
#include <stdint.h>

typedef int64_t (*invoke_fn)(const uint8_t *, uint64_t, uint8_t *, uint64_t);
typedef uint64_t (*session_open_fn)(void);
typedef uint64_t (*session_open_trust_fn)(const uint8_t *, uint64_t, int64_t);
typedef int64_t (*session_plugin_fn)(uint64_t, const uint8_t *, uint64_t);
typedef int64_t (*session_invoke_fn)(uint64_t, const uint8_t *, uint64_t, uint8_t *, uint64_t);
typedef int64_t (*session_close_fn)(uint64_t);

static void *load_lib(void) {
    static _Thread_local void *lib;
    if (!lib) {
#ifdef __ANDROID__
        const char *path = "libprovider_host_probe.so";
#else
        const char *path = "@executable_path/libprovider_host_probe.dylib";
#endif
        lib = dlopen(path, RTLD_LOCAL | RTLD_NOW);
    }
    return lib;
}

int64_t read_fixture(const uint8_t *input, uint64_t len, uint8_t *out, uint64_t capacity) {
    static _Thread_local invoke_fn invoke;
    if (!invoke) {
        void *lib = load_lib();
        if (!lib) return -5;
        invoke = (invoke_fn)dlsym(lib, "fixture_invoke");
        if (!invoke) return -6;
    }
    return invoke(input, len, out, capacity);
}

uint64_t session_open(void) {
    static _Thread_local session_open_fn open_fn;
    if (!open_fn) {
        void *lib = load_lib();
        if (!lib) return 0;
        open_fn = (session_open_fn)dlsym(lib, "fixture_session_open");
        if (!open_fn) return 0;
    }
    return open_fn();
}

uint64_t session_open_trust(const uint8_t *dir, uint64_t len, int64_t offline) {
    static _Thread_local session_open_trust_fn open_trust_fn;
    if (!open_trust_fn) {
        void *lib = load_lib();
        if (!lib) return 0;
        open_trust_fn = (session_open_trust_fn)dlsym(lib, "fixture_session_open_trust");
        if (!open_trust_fn) return 0;
    }
    return open_trust_fn(dir, len, offline);
}

int64_t session_activate(uint64_t handle, const uint8_t *plugin, uint64_t len) {
    static _Thread_local session_plugin_fn activate_fn;
    if (!activate_fn) {
        void *lib = load_lib();
        if (!lib) return -5;
        activate_fn = (session_plugin_fn)dlsym(lib, "fixture_session_activate");
        if (!activate_fn) return -6;
    }
    return activate_fn(handle, plugin, len);
}

int64_t session_reactivate(uint64_t handle, const uint8_t *plugin, uint64_t len) {
    static _Thread_local session_plugin_fn reactivate_fn;
    if (!reactivate_fn) {
        void *lib = load_lib();
        if (!lib) return -5;
        reactivate_fn = (session_plugin_fn)dlsym(lib, "fixture_session_reactivate");
        if (!reactivate_fn) return -6;
    }
    return reactivate_fn(handle, plugin, len);
}

int64_t session_deactivate(uint64_t handle, const uint8_t *plugin, uint64_t len) {
    static _Thread_local session_plugin_fn deactivate_fn;
    if (!deactivate_fn) {
        void *lib = load_lib();
        if (!lib) return -5;
        deactivate_fn = (session_plugin_fn)dlsym(lib, "fixture_session_deactivate");
        if (!deactivate_fn) return -6;
    }
    return deactivate_fn(handle, plugin, len);
}

int64_t session_invoke(uint64_t handle, const uint8_t *input, uint64_t len, uint8_t *out, uint64_t capacity) {
    static _Thread_local session_invoke_fn invoke_fn;
    if (!invoke_fn) {
        void *lib = load_lib();
        if (!lib) return -5;
        invoke_fn = (session_invoke_fn)dlsym(lib, "fixture_session_invoke");
        if (!invoke_fn) return -6;
    }
    return invoke_fn(handle, input, len, out, capacity);
}

int64_t session_close(uint64_t handle) {
    static _Thread_local session_close_fn close_fn;
    if (!close_fn) {
        void *lib = load_lib();
        if (!lib) return -5;
        close_fn = (session_close_fn)dlsym(lib, "fixture_session_close");
        if (!close_fn) return -6;
    }
    return close_fn(handle);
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
    if (!mode) return 0;
    if (strcmp(mode, "live-lyrics") == 0) return 1;
    if (strcmp(mode, "live-ytm") == 0) return 2;
    if (strcmp(mode, "trust-install") == 0) return 3;
    if (strcmp(mode, "trust-restore") == 0) return 4;
    if (strcmp(mode, "trust-refuse") == 0) return 5;
    if (strcmp(mode, "trust-tampered") == 0) return 6;
    return 0;
#endif
}

int64_t trust_dir(uint8_t *out, uint64_t capacity) {
#ifdef __ANDROID__
    (void)out;
    (void)capacity;
    return 0;
#else
    const char *dir = getenv("VEHICOULE_PROVIDER_TRUST_DIR");
    if (!dir || dir[0] == '\0') return 0;
    size_t n = strlen(dir);
    if (n > capacity) return -2;
    memcpy(out, dir, n);
    return (int64_t)n;
#endif
}
