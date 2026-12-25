#include <jni.h>
#include <stdint.h>
#include <string.h>
#include <sys/resource.h>
#include "probe.h"

JNIEXPORT jint JNICALL Java_org_vehicoule_providercheck_Check_runCheck(JNIEnv *env, jclass type) {
    (void)env;
    (void)type;
    if (blood_thread_enter() != 0) return -1;
    int result = vc_provider_check();
    int trap = blood_last_trap_code();
    blood_thread_leave();
    return trap == 0 ? result : -2;
}

JNIEXPORT jint JNICALL Java_org_vehicoule_providercheck_Check_runTrustCheck(
        JNIEnv *env, jclass type, jbyteArray dir, jint mode) {
    (void)type;
    if (!dir) return -3;
    jsize n = (*env)->GetArrayLength(env, dir);
    if (n <= 0 || n > 4096) return -3;
    uint8_t bytes[4096];
    (*env)->GetByteArrayRegion(env, dir, 0, n, (jbyte *)bytes);
    if ((*env)->ExceptionCheck(env) || memchr(bytes, 0, (size_t)n)) return -3;
    if (blood_thread_enter() != 0) return -1;
    int result = vc_provider_trust_check(bytes, (uint64_t)n, (int64_t)mode);
    int trap = blood_last_trap_code();
    blood_thread_leave();
    return trap == 0 ? result : -2;
}

JNIEXPORT jlong JNICALL Java_org_vehicoule_providercheck_Check_peakRss(JNIEnv *env, jclass type) {
    (void)env;
    (void)type;
    struct rusage usage;
    return getrusage(RUSAGE_SELF, &usage) == 0 ? usage.ru_maxrss : -1;
}
