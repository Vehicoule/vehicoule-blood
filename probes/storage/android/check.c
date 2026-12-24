#include <jni.h>
#include <stdint.h>
#include <string.h>
#include <sys/resource.h>
#include "storage.h"

JNIEXPORT jint JNICALL Java_org_vehicoule_storagecheck_Check_runStep(
        JNIEnv *env, jclass type, jbyteArray path, jint step) {
    (void)type;
    if (!path || step <= 0) return -3;
    jsize n = (*env)->GetArrayLength(env, path);
    if (n <= 0 || n > 4096) return -3;
    uint8_t bytes[4096];
    (*env)->GetByteArrayRegion(env, path, 0, n, (jbyte *)bytes);
    if ((*env)->ExceptionCheck(env) || memchr(bytes, 0, (size_t)n)) return -3;
    if (blood_thread_enter() != 0) return -4;
    int64_t result = vc_storage_dense_step(bytes, (uint64_t)n, (uint64_t)step);
    int trap = blood_last_trap_code();
    blood_thread_leave();
    return trap == 0 ? (jint)result : -5;
}

JNIEXPORT jint JNICALL Java_org_vehicoule_storagecheck_Check_runMigrationCheck(
        JNIEnv *env, jclass type, jbyteArray dir) {
    (void)type;
    if (!dir) return -3;
    jsize n = (*env)->GetArrayLength(env, dir);
    if (n <= 0 || n > 4096) return -3;
    uint8_t bytes[4096];
    (*env)->GetByteArrayRegion(env, dir, 0, n, (jbyte *)bytes);
    if ((*env)->ExceptionCheck(env) || memchr(bytes, 0, (size_t)n)) return -3;
    if (blood_thread_enter() != 0) return -4;
    int64_t result = vc_storage_android_migration_check(bytes, (uint64_t)n);
    int trap = blood_last_trap_code();
    blood_thread_leave();
    return trap == 0 ? (jint)result : -5;
}

JNIEXPORT jint JNICALL Java_org_vehicoule_storagecheck_Check_runSyncCheck(
        JNIEnv *env, jclass type, jbyteArray dir) {
    (void)type;
    if (!dir) return -3;
    jsize n = (*env)->GetArrayLength(env, dir);
    if (n <= 0 || n > 4096) return -3;
    uint8_t bytes[4096];
    (*env)->GetByteArrayRegion(env, dir, 0, n, (jbyte *)bytes);
    if ((*env)->ExceptionCheck(env) || memchr(bytes, 0, (size_t)n)) return -3;
    if (blood_thread_enter() != 0) return -4;
    int64_t result = vc_storage_sync_check(bytes, (uint64_t)n);
    int trap = blood_last_trap_code();
    blood_thread_leave();
    return trap == 0 ? (jint)result : -5;
}

JNIEXPORT jint JNICALL Java_org_vehicoule_storagecheck_Check_runCrashCheck(
        JNIEnv *env, jclass type, jbyteArray dir) {
    (void)type;
    if (!dir) return -3;
    jsize n = (*env)->GetArrayLength(env, dir);
    if (n <= 0 || n > 4096) return -3;
    uint8_t bytes[4096];
    (*env)->GetByteArrayRegion(env, dir, 0, n, (jbyte *)bytes);
    if ((*env)->ExceptionCheck(env) || memchr(bytes, 0, (size_t)n)) return -3;
    if (blood_thread_enter() != 0) return -4;
    int64_t result = vc_storage_crash_check(bytes, (uint64_t)n);
    int trap = blood_last_trap_code();
    blood_thread_leave();
    return trap == 0 ? (jint)result : -5;
}

JNIEXPORT jlong JNICALL Java_org_vehicoule_storagecheck_Check_peakRss(
        JNIEnv *env, jclass type) {
    (void)env;
    (void)type;
    struct rusage usage;
    return getrusage(RUSAGE_SELF, &usage) == 0 ? usage.ru_maxrss : -1;
}
