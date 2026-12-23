#include <jni.h>
#include "media.h"

JNIEXPORT jlong JNICALL Java_org_vehicoule_mediacheck_Check_restore(
        JNIEnv *env, jclass type, jbyteArray path, jint kind, jlong value) {
    (void)type;
    jsize n = (*env)->GetArrayLength(env, path);
    if (n <= 0 || n > 4096 || value < 0) return 0;
    uint8_t bytes[4096];
    (*env)->GetByteArrayRegion(env, path, 0, n, (jbyte *)bytes);
    if ((*env)->ExceptionCheck(env) || blood_thread_enter() != 0) return 0;
    uint64_t result = vc_media_resume(bytes, n, kind, value);
    int trap = blood_last_trap_code();
    blood_thread_leave();
    return trap == 0 ? (jlong)result : 0;
}
