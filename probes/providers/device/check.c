#include <jni.h>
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

#include <sys/resource.h>

JNIEXPORT jlong JNICALL Java_org_vehicoule_providercheck_Check_peakRss(JNIEnv *env, jclass type) {
    (void)env;
    (void)type;
    struct rusage usage;
    return getrusage(RUSAGE_SELF, &usage) == 0 ? usage.ru_maxrss : -1;
}
