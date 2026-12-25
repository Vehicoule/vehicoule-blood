// Included in the generated NativeActivity translation unit. All callbacks
// run on the owning UI thread. Java only keeps a generational token.
#pragma once
#include <jni.h>

static jboolean JNICALL probe_press(JNIEnv *env, jobject owner, jlong token, jlong id) {
    BloodAndroidHost *s = blood_android_host_from_token((uint64_t)token);
    if (!s || !s->activity || s->destroyed || s->stopped || s->paused || s->trapped ||
        !s->configured || s->event_in_flight || s->configure_in_flight || s->draining_retired ||
        !(*env)->IsSameObject(env, owner, s->activity->clazz)) return JNI_FALSE;
    blood_android_pin(s);
    bool ok = blood_android_dispatch_pinned(s, UI_EV_A11Y_ACTION, UI_A11Y_ACT_PRESS,
        (int32_t)(uint32_t)id, (int32_t)((uint64_t)id >> 32),
        blood_android_mono_ns(), NULL, 0, false);
    (void)blood_android_unpin(s);
    return ok ? JNI_TRUE : JNI_FALSE;
}

static bool probe_register(ANativeActivity *activity) {
    JNIEnv *env = activity->env;
    jclass cls = (*env)->GetObjectClass(env, activity->clazz);
    if (!cls) return false;
    const JNINativeMethod method = { "press", "(JJ)Z", (void *)probe_press };
    jint rc = (*env)->RegisterNatives(env, cls, &method, 1);
    (*env)->DeleteLocalRef(env, cls);
    return rc == JNI_OK;
}

static bool probe_publish(BloodAndroidHost *s, const A11yNode *nodes, uint64_t count,
                          const uint8_t *bytes, uint64_t size) {
    static_assert(sizeof(A11yNode) == 64 && offsetof(A11yNode, role) == 56);
    static_assert(UI_A11Y_ROLE_BUTTON == 7 && UI_A11Y_FLAG_DISABLED == 8);
    if (!s->activity || count > 256u || size > 65536u ||
        (count && !nodes) || (size && !bytes)) return false;
    for (uint64_t i = 0; i < count; ++i) {
        const A11yNode *n = &nodes[i];
        if ((uint64_t)n->label_at + n->label_len > size ||
            (uint64_t)n->value_at + n->value_len > size) return false;
    }
    JNIEnv *env = s->activity->env;
    jobject owner = s->activity->clazz;
    bool ok = false;
    if ((*env)->PushLocalFrame(env, 4) < 0) goto error;
    jclass cls = (*env)->GetObjectClass(env, owner);
    if (!cls) goto done;
    jmethodID update = (*env)->GetMethodID(env, cls, "update", "(JF[B[B)V");
    if (!update) goto done;

    // Copy the borrowed frame before leaving Blood. Neither pointer escapes.
    jsize len = (jsize)(count * sizeof(*nodes));
    jbyteArray records = (*env)->NewByteArray(env, len);
    if (!records) goto done;
    jbyteArray text = (*env)->NewByteArray(env, (jsize)size);
    if (!text) goto done;
    if (len) (*env)->SetByteArrayRegion(env, records, 0, len, (const jbyte *)nodes);
    if ((*env)->ExceptionCheck(env)) goto done;
    if (size) (*env)->SetByteArrayRegion(env, text, 0, (jsize)size, (const jbyte *)bytes);
    if ((*env)->ExceptionCheck(env)) goto done;
    (*env)->CallVoidMethod(env, owner, update, (jlong)s->frame_token, (jfloat)s->scale, records, text);
    ok = !(*env)->ExceptionCheck(env);
done:
    (*env)->PopLocalFrame(env, NULL);
    if (ok) return true;
error:
    if ((*env)->ExceptionCheck(env)) (*env)->ExceptionClear(env);
    __android_log_print(ANDROID_LOG_ERROR, "VehicouleProbe", "accessibility update failed");
    return false;
}
