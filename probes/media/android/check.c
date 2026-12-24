#define _GNU_SOURCE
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

// App-private paths use standard UTF-8 bytes from Java. Never fall back to
// rename(), which could replace a concurrent winner.
#include <errno.h>
#include <fcntl.h>
#include <stdio.h>
#include <string.h>

static int copy_path(JNIEnv *env, jbyteArray src, char *out, size_t capacity) {
    jsize n = (*env)->GetArrayLength(env, src);
    if (n <= 0 || (size_t)n >= capacity) return 0;
    (*env)->GetByteArrayRegion(env, src, 0, n, (jbyte *)out);
    if ((*env)->ExceptionCheck(env) || memchr(out, 0, n)) return 0;
    out[n] = 0;
    return 1;
}

JNIEXPORT jint JNICALL Java_org_vehicoule_mediacheck_OfflineCopy_publishExclusive(
        JNIEnv *env, jclass type, jbyteArray source, jbyteArray target) {
    (void)type;
    char from[4096], to[4096];
    if (!copy_path(env, source, from, sizeof(from)) ||
        !copy_path(env, target, to, sizeof(to))) return EINVAL;
    if (renameat2(AT_FDCWD, from, AT_FDCWD, to, RENAME_NOREPLACE) == 0) return 0;
    return errno;
}

// Keep the Blood arena attached until the Java decoder has returned. An
// exception leaves the checkpoint untouched and propagates after cleanup.
JNIEXPORT jboolean JNICALL Java_org_vehicoule_mediacheck_Check_decodeSeek(
        JNIEnv *env, jclass type, jbyteArray path, jint kind, jint target, jobject decoder) {
    (void)type;
    char db[4096];
    if (!copy_path(env, path, db, sizeof(db)) || target <= 0 || !decoder) return JNI_FALSE;
    jclass cls = (*env)->GetObjectClass(env, decoder);
    if (!cls) return JNI_FALSE;
    jmethodID seek = (*env)->GetMethodID(env, cls, "seek", "(I)I");
    if (!seek || blood_thread_enter() != 0) return JNI_FALSE;
    uint64_t handle = vc_seek_begin(kind, target);
    int ok = 0;
    if (handle && !blood_last_trap_code()) {
        jint actual = (*env)->CallIntMethod(env, decoder, seek, target);
        if (!(*env)->ExceptionCheck(env) && actual > 0) {
            ok = vc_seek_finish(handle, (const uint8_t *)db, strlen(db), actual)
                && !blood_last_trap_code();
        }
    }
    if (handle && (!vc_seek_close(handle) || blood_last_trap_code())) ok = 0;
    blood_thread_leave();
    return ok ? JNI_TRUE : JNI_FALSE;
}

// These three methods run synchronously on one worker. Java always ends a
// successful begin in finally, including on read, grant or rename failure.
JNIEXPORT jlong JNICALL Java_org_vehicoule_mediacheck_OfflineCopy_begin(
        JNIEnv *env, jclass type, jint kind) {
    (void)env; (void)type;
    if (blood_thread_enter() != 0) return 0;
    uint64_t handle = vc_copy_begin(kind);
    if (!handle || blood_last_trap_code()) {
        blood_thread_leave();
        return 0;
    }
    return (jlong)handle;
}

JNIEXPORT jboolean JNICALL Java_org_vehicoule_mediacheck_OfflineCopy_complete(
        JNIEnv *env, jclass type, jlong handle, jlong bytes) {
    (void)env; (void)type;
    return bytes >= 0 && vc_copy_complete(handle, bytes) && !blood_last_trap_code();
}

JNIEXPORT jlong JNICALL Java_org_vehicoule_mediacheck_OfflineCopy_end(
        JNIEnv *env, jclass type, jlong handle, jboolean published) {
    (void)env; (void)type;
    int64_t result = vc_copy_end(handle, published == JNI_TRUE);
    int trap = blood_last_trap_code();
    blood_thread_leave();
    return trap ? -1 : result;
}

// Live playback + AudioFocus session runs strictly on the media-check worker thread.
// FocusAudioCheck closes any successful handle in finally so blood_thread_leave always runs.
JNIEXPORT jlong JNICALL Java_org_vehicoule_mediacheck_FocusAudioCheck_liveOpen(
        JNIEnv *env, jclass type, jlong session) {
    (void)env; (void)type;
    if (session <= 0 || blood_thread_enter() != 0) return 0;
    uint64_t handle = vc_live_open((uint64_t)session);
    if (!handle || blood_last_trap_code()) {
        blood_thread_leave();
        return 0;
    }
    return (jlong)handle;
}

JNIEXPORT jlong JNICALL Java_org_vehicoule_mediacheck_FocusAudioCheck_liveNewLoad(
        JNIEnv *env, jclass type, jlong handle) {
    (void)env; (void)type;
    if (handle == 0) return 0;
    uint64_t serial = vc_live_new_load((uint64_t)handle);
    return blood_last_trap_code() ? 0 : (jlong)serial;
}

JNIEXPORT jint JNICALL Java_org_vehicoule_mediacheck_FocusAudioCheck_liveFocus(
        JNIEnv *env, jclass type, jlong handle, jlong loadSerial, jint event) {
    (void)env; (void)type;
    if (handle == 0 || loadSerial <= 0) return -1;
    int32_t decision = vc_live_focus((uint64_t)handle, (uint64_t)loadSerial, (int32_t)event);
    return blood_last_trap_code() ? -1 : (jint)decision;
}

JNIEXPORT jlong JNICALL Java_org_vehicoule_mediacheck_FocusAudioCheck_liveSeekStart(
        JNIEnv *env, jclass type, jlong handle, jlong loadSerial, jlong targetMs) {
    (void)env; (void)type;
    if (handle == 0 || loadSerial <= 0 || targetMs < 0) return 0;
    uint64_t seekId = vc_live_seek_start((uint64_t)handle, (uint64_t)loadSerial, (uint64_t)targetMs);
    return blood_last_trap_code() ? 0 : (jlong)seekId;
}

JNIEXPORT jboolean JNICALL Java_org_vehicoule_mediacheck_FocusAudioCheck_liveSeekConfirm(
        JNIEnv *env, jclass type, jlong handle, jlong seekId, jlong actualMs) {
    (void)env; (void)type;
    if (handle == 0 || seekId <= 0 || actualMs < 0) return JNI_FALSE;
    bool ok = vc_live_seek_confirm((uint64_t)handle, (uint64_t)seekId, (uint64_t)actualMs);
    return (ok && !blood_last_trap_code()) ? JNI_TRUE : JNI_FALSE;
}

JNIEXPORT jboolean JNICALL Java_org_vehicoule_mediacheck_FocusAudioCheck_liveSample(
        JNIEnv *env, jclass type, jlong handle, jlong loadSerial, jlong seekId, jlong ms) {
    (void)env; (void)type;
    if (handle == 0 || loadSerial <= 0 || seekId < 0 || ms < 0) return JNI_FALSE;
    bool ok = vc_live_sample((uint64_t)handle, (uint64_t)loadSerial, (uint64_t)seekId, (uint64_t)ms);
    return (ok && !blood_last_trap_code()) ? JNI_TRUE : JNI_FALSE;
}

JNIEXPORT jlong JNICALL Java_org_vehicoule_mediacheck_FocusAudioCheck_livePosition(
        JNIEnv *env, jclass type, jlong handle) {
    (void)env; (void)type;
    if (handle == 0) return 0;
    uint64_t pos = vc_live_position((uint64_t)handle);
    return blood_last_trap_code() ? 0 : (jlong)pos;
}

JNIEXPORT jlong JNICALL Java_org_vehicoule_mediacheck_FocusAudioCheck_liveSave(
        JNIEnv *env, jclass type, jlong handle, jbyteArray path) {
    (void)type;
    char db[4096];
    if (handle == 0 || !copy_path(env, path, db, sizeof(db))) return 0;
    uint64_t pos = vc_live_save((uint64_t)handle, (const uint8_t *)db, strlen(db));
    return blood_last_trap_code() ? 0 : (jlong)pos;
}

JNIEXPORT jboolean JNICALL Java_org_vehicoule_mediacheck_FocusAudioCheck_liveClose(
        JNIEnv *env, jclass type, jlong handle) {
    (void)env; (void)type;
    bool ok = handle != 0 && vc_live_close((uint64_t)handle);
    int trap = blood_last_trap_code();
    blood_thread_leave();
    return (ok && !trap) ? JNI_TRUE : JNI_FALSE;
}

// Local file revocation + relink session runs strictly on the media-check worker thread.
JNIEXPORT jlong JNICALL Java_org_vehicoule_mediacheck_LocalFileRelinkCheck_relinkOpen(
        JNIEnv *env, jclass type, jlong session) {
    (void)env; (void)type;
    if (session <= 0 || blood_thread_enter() != 0) return 0;
    uint64_t handle = vc_relink_open((uint64_t)session);
    if (!handle || blood_last_trap_code()) {
        blood_thread_leave();
        return 0;
    }
    return (jlong)handle;
}

JNIEXPORT jboolean JNICALL Java_org_vehicoule_mediacheck_LocalFileRelinkCheck_relinkVerify(
        JNIEnv *env, jclass type, jlong handle, jlong fileId, jlong kind) {
    (void)env; (void)type;
    if (handle == 0 || fileId <= 0 || kind <= 0) return JNI_FALSE;
    bool ok = vc_relink_verify((uint64_t)handle, (uint64_t)fileId, (uint64_t)kind);
    return (ok && !blood_last_trap_code()) ? JNI_TRUE : JNI_FALSE;
}

JNIEXPORT jboolean JNICALL Java_org_vehicoule_mediacheck_LocalFileRelinkCheck_relinkRevoke(
        JNIEnv *env, jclass type, jlong handle, jlong fileId, jlong kind) {
    (void)env; (void)type;
    if (handle == 0 || fileId <= 0 || kind <= 0) return JNI_FALSE;
    bool ok = vc_relink_revoke((uint64_t)handle, (uint64_t)fileId, (uint64_t)kind);
    return (ok && !blood_last_trap_code()) ? JNI_TRUE : JNI_FALSE;
}

JNIEXPORT jlong JNICALL Java_org_vehicoule_mediacheck_LocalFileRelinkCheck_relinkResolved(
        JNIEnv *env, jclass type, jlong handle, jlong kind) {
    (void)env; (void)type;
    if (handle == 0 || kind <= 0) return 0;
    uint64_t id = vc_relink_resolved((uint64_t)handle, (uint64_t)kind);
    return blood_last_trap_code() ? 0 : (jlong)id;
}

JNIEXPORT jboolean JNICALL Java_org_vehicoule_mediacheck_LocalFileRelinkCheck_relinkIsFavorite(
        JNIEnv *env, jclass type, jlong handle, jlong kind) {
    (void)env; (void)type;
    if (handle == 0 || kind <= 0) return JNI_FALSE;
    bool fav = vc_relink_is_favorite((uint64_t)handle, (uint64_t)kind);
    return (fav && !blood_last_trap_code()) ? JNI_TRUE : JNI_FALSE;
}

JNIEXPORT jboolean JNICALL Java_org_vehicoule_mediacheck_LocalFileRelinkCheck_relinkSave(
        JNIEnv *env, jclass type, jlong handle, jbyteArray path) {
    (void)type;
    char db[4096];
    if (handle == 0 || !copy_path(env, path, db, sizeof(db))) return JNI_FALSE;
    bool ok = vc_relink_save((uint64_t)handle, (const uint8_t *)db, strlen(db));
    return (ok && !blood_last_trap_code()) ? JNI_TRUE : JNI_FALSE;
}

JNIEXPORT jboolean JNICALL Java_org_vehicoule_mediacheck_LocalFileRelinkCheck_relinkClose(
        JNIEnv *env, jclass type, jlong handle) {
    (void)env; (void)type;
    bool ok = handle != 0 && vc_relink_close((uint64_t)handle);
    int trap = blood_last_trap_code();
    blood_thread_leave();
    return (ok && !trap) ? JNI_TRUE : JNI_FALSE;
}

JNIEXPORT jboolean JNICALL Java_org_vehicoule_mediacheck_LocalFileRelinkCheck_relinkRestoreCheck(
        JNIEnv *env, jclass type, jbyteArray path) {
    (void)type;
    char db[4096];
    if (!copy_path(env, path, db, sizeof(db)) || blood_thread_enter() != 0) return JNI_FALSE;
    bool ok = vc_relink_restore_check((const uint8_t *)db, strlen(db));
    int trap = blood_last_trap_code();
    blood_thread_leave();
    return (ok && !trap) ? JNI_TRUE : JNI_FALSE;
}

// Concurrent reading + audible AudioTrack session runs strictly on the media-check worker thread.
JNIEXPORT jlong JNICALL Java_org_vehicoule_mediacheck_ReadWhileListeningCheck_concurrentOpen(
        JNIEnv *env, jclass type, jlong session) {
    (void)env; (void)type;
    if (session <= 0 || blood_thread_enter() != 0) return 0;
    uint64_t handle = vc_concurrent_open((uint64_t)session);
    if (!handle || blood_last_trap_code()) {
        blood_thread_leave();
        return 0;
    }
    return (jlong)handle;
}

JNIEXPORT jboolean JNICALL Java_org_vehicoule_mediacheck_ReadWhileListeningCheck_concurrentMusicPos(
        JNIEnv *env, jclass type, jlong handle, jlong ms) {
    (void)env; (void)type;
    if (handle == 0 || ms < 0) return JNI_FALSE;
    bool ok = vc_concurrent_music_pos((uint64_t)handle, (uint64_t)ms);
    return (ok && !blood_last_trap_code()) ? JNI_TRUE : JNI_FALSE;
}

JNIEXPORT jboolean JNICALL Java_org_vehicoule_mediacheck_ReadWhileListeningCheck_concurrentMarkReading(
        JNIEnv *env, jclass type, jlong handle, jlong section, jlong offset) {
    (void)env; (void)type;
    if (handle == 0 || section < 0 || offset < 0) return JNI_FALSE;
    bool ok = vc_concurrent_mark_reading((uint64_t)handle, (uint64_t)section, (uint64_t)offset);
    return (ok && !blood_last_trap_code()) ? JNI_TRUE : JNI_FALSE;
}

JNIEXPORT jboolean JNICALL Java_org_vehicoule_mediacheck_ReadWhileListeningCheck_concurrentSave(
        JNIEnv *env, jclass type, jlong handle, jbyteArray path) {
    (void)type;
    char db[4096];
    if (handle == 0 || !copy_path(env, path, db, sizeof(db))) return JNI_FALSE;
    bool ok = vc_concurrent_save((uint64_t)handle, (const uint8_t *)db, strlen(db));
    return (ok && !blood_last_trap_code()) ? JNI_TRUE : JNI_FALSE;
}

JNIEXPORT jboolean JNICALL Java_org_vehicoule_mediacheck_ReadWhileListeningCheck_concurrentClose(
        JNIEnv *env, jclass type, jlong handle) {
    (void)env; (void)type;
    bool ok = handle != 0 && vc_concurrent_close((uint64_t)handle);
    int trap = blood_last_trap_code();
    blood_thread_leave();
    return (ok && !trap) ? JNI_TRUE : JNI_FALSE;
}

JNIEXPORT jboolean JNICALL Java_org_vehicoule_mediacheck_ReadWhileListeningCheck_concurrentRestoreCheck(
        JNIEnv *env, jclass type, jbyteArray path, jlong expectedMusicMs, jlong expectedOffset) {
    (void)type;
    char db[4096];
    if (!copy_path(env, path, db, sizeof(db)) || expectedMusicMs < 0 || expectedOffset < 0
            || blood_thread_enter() != 0) {
        return JNI_FALSE;
    }
    bool ok = vc_concurrent_restore_check(
            (const uint8_t *)db, strlen(db), (uint64_t)expectedMusicMs, (uint64_t)expectedOffset);
    int trap = blood_last_trap_code();
    blood_thread_leave();
    return (ok && !trap) ? JNI_TRUE : JNI_FALSE;
}

// Queue restore with duplicate occurrences + stale command replay runs the whole
// three-session scenario synchronously on the media-check worker thread.
// Returns 0 on full pass, the Blood step code on failure, -1 on trap or bad input.
JNIEXPORT jlong JNICALL Java_org_vehicoule_mediacheck_QueueRestoreCheck_queueRestoreCheck(
        JNIEnv *env, jclass type, jbyteArray path) {
    (void)type;
    char db[4096];
    if (!copy_path(env, path, db, sizeof(db)) || blood_thread_enter() != 0) return -1;
    int64_t code = vc_queue_restore_check((const uint8_t *)db, strlen(db));
    int trap = blood_last_trap_code();
    blood_thread_leave();
    return trap ? -1 : (jlong)code;
}

// Multi-track video audio/subtitle switching + alternate cut isolation runs the
// whole two-session scenario synchronously on the media-check worker thread.
JNIEXPORT jlong JNICALL Java_org_vehicoule_mediacheck_VideoTracksCheck_videoTracksCheck(
        JNIEnv *env, jclass type, jbyteArray path, jlong audioFirst, jlong audioSecond,
        jlong subtitleFirst, jlong subtitleSecond) {
    (void)type;
    char db[4096];
    if (audioFirst <= 0 || audioSecond <= 0 || subtitleFirst <= 0 || subtitleSecond <= 0
            || !copy_path(env, path, db, sizeof(db)) || blood_thread_enter() != 0) {
        return -1;
    }
    int64_t code = vc_video_tracks_check((const uint8_t *)db, strlen(db),
            (uint64_t)audioFirst, (uint64_t)audioSecond,
            (uint64_t)subtitleFirst, (uint64_t)subtitleSecond);
    int trap = blood_last_trap_code();
    blood_thread_leave();
    return trap ? -1 : (jlong)code;
}

// HTTP download transfer, offline file loss and live range stream fallback runs
// the whole two-session scenario synchronously on the media-check worker thread.
// Returns 0 on full pass, the Blood step code on failure, -1 on trap or bad input.
JNIEXPORT jlong JNICALL Java_org_vehicoule_mediacheck_DownloadFallbackCheck_downloadFallbackCheck(
        JNIEnv *env, jclass type, jbyteArray path, jlong downloadBytes, jlong offlineMs,
        jlong streamMs) {
    (void)type;
    char db[4096];
    if (downloadBytes <= 0 || offlineMs <= 0 || streamMs <= 0 || offlineMs >= streamMs
            || !copy_path(env, path, db, sizeof(db)) || blood_thread_enter() != 0) {
        return -1;
    }
    int64_t code = vc_download_fallback_check((const uint8_t *)db, strlen(db),
            (uint64_t)downloadBytes, (uint64_t)offlineMs, (uint64_t)streamMs);
    int trap = blood_last_trap_code();
    blood_thread_leave();
    return trap ? -1 : (jlong)code;
}

// Async streaming decoder cancellation deadline + late-frame rejection runs the
// whole two-session scenario synchronously on the media-check worker thread.
// Returns 0 on full pass, the Blood step code on failure, -1 on trap or bad input.
JNIEXPORT jlong JNICALL Java_org_vehicoule_mediacheck_DecoderDeadlineCheck_runDeadlineCheck(
        JNIEnv *env, jclass type, jbyteArray path, jlong fastPosMs, jlong latePosMs) {
    (void)type;
    char db[4096];
    if (fastPosMs <= 0 || latePosMs <= 0 || latePosMs >= fastPosMs
            || !copy_path(env, path, db, sizeof(db)) || blood_thread_enter() != 0) {
        return -1;
    }
    int64_t code = vc_decoder_deadline_check((const uint8_t *)db, strlen(db),
            (uint64_t)fastPosMs, (uint64_t)latePosMs);
    int trap = blood_last_trap_code();
    blood_thread_leave();
    return trap ? -1 : (jlong)code;
}

// Restored duplicate-occurrence queue wired into real MediaSession skip controls
// runs the whole three-session scenario synchronously on the media-check worker
// thread. Returns 0 on full pass, the Blood step code on failure, -1 on trap or
// bad input.
JNIEXPORT jlong JNICALL Java_org_vehicoule_mediacheck_QueueMediaSessionCheck_runQueueMediaSessionCheck(
        JNIEnv *env, jclass type, jbyteArray path, jlong skipNextPosMs, jlong skipPrevPosMs) {
    (void)type;
    char db[4096];
    if (skipNextPosMs <= 0 || skipPrevPosMs <= 0
            || !copy_path(env, path, db, sizeof(db)) || blood_thread_enter() != 0) {
        return -1;
    }
    int64_t code = vc_queue_mediasession_check((const uint8_t *)db, strlen(db),
            (uint64_t)skipNextPosMs, (uint64_t)skipPrevPosMs);
    int trap = blood_last_trap_code();
    blood_thread_leave();
    return trap ? -1 : (jlong)code;
}

// Album browse refresh with repeated occurrences and credits runs the whole
// three-session scenario synchronously on the media-check worker thread.
// Returns 0 on full pass, the Blood step code on failure, -1 on trap or bad input.
JNIEXPORT jlong JNICALL Java_org_vehicoule_mediacheck_AlbumRefreshCheck_albumRefreshCheck(
        JNIEnv *env, jclass type, jbyteArray path) {
    (void)type;
    char db[4096];
    if (!copy_path(env, path, db, sizeof(db)) || blood_thread_enter() != 0) return -1;
    int64_t code = vc_album_refresh_check((const uint8_t *)db, strlen(db));
    int trap = blood_last_trap_code();
    blood_thread_leave();
    return trap ? -1 : (jlong)code;
}

// SAF URI grant revocation + relink session runs strictly on the media-check
// worker thread. Mirrors the LocalFileRelinkCheck pattern but for
// ContentProvider URI grants enforced by ProbeDocumentsProvider.
JNIEXPORT jlong JNICALL Java_org_vehicoule_mediacheck_SafUriGrantCheck_safOpen(
        JNIEnv *env, jclass type, jlong session) {
    (void)env; (void)type;
    if (session <= 0 || blood_thread_enter() != 0) return 0;
    uint64_t handle = vc_saf_open((uint64_t)session);
    if (!handle || blood_last_trap_code()) {
        blood_thread_leave();
        return 0;
    }
    return (jlong)handle;
}

JNIEXPORT jboolean JNICALL Java_org_vehicoule_mediacheck_SafUriGrantCheck_safVerify(
        JNIEnv *env, jclass type, jlong handle, jlong fileId, jlong kind) {
    (void)env; (void)type;
    if (handle == 0 || fileId <= 0 || kind <= 0) return JNI_FALSE;
    bool ok = vc_saf_verify((uint64_t)handle, (uint64_t)fileId, (uint64_t)kind);
    return (ok && !blood_last_trap_code()) ? JNI_TRUE : JNI_FALSE;
}

JNIEXPORT jboolean JNICALL Java_org_vehicoule_mediacheck_SafUriGrantCheck_safRevoke(
        JNIEnv *env, jclass type, jlong handle, jlong fileId, jlong kind) {
    (void)env; (void)type;
    if (handle == 0 || fileId <= 0 || kind <= 0) return JNI_FALSE;
    bool ok = vc_saf_revoke((uint64_t)handle, (uint64_t)fileId, (uint64_t)kind);
    return (ok && !blood_last_trap_code()) ? JNI_TRUE : JNI_FALSE;
}

JNIEXPORT jlong JNICALL Java_org_vehicoule_mediacheck_SafUriGrantCheck_safResolved(
        JNIEnv *env, jclass type, jlong handle, jlong kind) {
    (void)env; (void)type;
    if (handle == 0 || kind <= 0) return 0;
    uint64_t id = vc_saf_resolved((uint64_t)handle, (uint64_t)kind);
    return blood_last_trap_code() ? 0 : (jlong)id;
}

JNIEXPORT jboolean JNICALL Java_org_vehicoule_mediacheck_SafUriGrantCheck_safIsFavorite(
        JNIEnv *env, jclass type, jlong handle, jlong kind) {
    (void)env; (void)type;
    if (handle == 0 || kind <= 0) return JNI_FALSE;
    bool fav = vc_saf_is_favorite((uint64_t)handle, (uint64_t)kind);
    return (fav && !blood_last_trap_code()) ? JNI_TRUE : JNI_FALSE;
}

JNIEXPORT jboolean JNICALL Java_org_vehicoule_mediacheck_SafUriGrantCheck_safSetPosition(
        JNIEnv *env, jclass type, jlong handle, jlong ms) {
    (void)env; (void)type;
    if (handle == 0 || ms < 0) return JNI_FALSE;
    bool ok = vc_saf_set_position((uint64_t)handle, (uint64_t)ms);
    return (ok && !blood_last_trap_code()) ? JNI_TRUE : JNI_FALSE;
}

JNIEXPORT jboolean JNICALL Java_org_vehicoule_mediacheck_SafUriGrantCheck_safSetBookmark(
        JNIEnv *env, jclass type, jlong handle) {
    (void)env; (void)type;
    if (handle == 0) return JNI_FALSE;
    bool ok = vc_saf_set_bookmark((uint64_t)handle);
    return (ok && !blood_last_trap_code()) ? JNI_TRUE : JNI_FALSE;
}

JNIEXPORT jboolean JNICALL Java_org_vehicoule_mediacheck_SafUriGrantCheck_safCheckBookmark(
        JNIEnv *env, jclass type, jlong handle) {
    (void)env; (void)type;
    if (handle == 0) return JNI_FALSE;
    bool ok = vc_saf_check_bookmark((uint64_t)handle);
    return (ok && !blood_last_trap_code()) ? JNI_TRUE : JNI_FALSE;
}

JNIEXPORT jlong JNICALL Java_org_vehicoule_mediacheck_SafUriGrantCheck_safPosition(
        JNIEnv *env, jclass type, jlong handle) {
    (void)env; (void)type;
    if (handle == 0) return 0;
    uint64_t pos = vc_saf_position((uint64_t)handle);
    return blood_last_trap_code() ? 0 : (jlong)pos;
}

JNIEXPORT jboolean JNICALL Java_org_vehicoule_mediacheck_SafUriGrantCheck_safSave(
        JNIEnv *env, jclass type, jlong handle, jbyteArray path) {
    (void)type;
    char db[4096];
    if (handle == 0 || !copy_path(env, path, db, sizeof(db))) return JNI_FALSE;
    bool ok = vc_saf_save((uint64_t)handle, (const uint8_t *)db, strlen(db));
    return (ok && !blood_last_trap_code()) ? JNI_TRUE : JNI_FALSE;
}

JNIEXPORT jboolean JNICALL Java_org_vehicoule_mediacheck_SafUriGrantCheck_safRestoreCheck(
        JNIEnv *env, jclass type, jbyteArray path) {
    (void)type;
    char db[4096];
    if (!copy_path(env, path, db, sizeof(db)) || blood_thread_enter() != 0) return JNI_FALSE;
    bool ok = vc_saf_restore_check((const uint8_t *)db, strlen(db));
    int trap = blood_last_trap_code();
    blood_thread_leave();
    return (ok && !trap) ? JNI_TRUE : JNI_FALSE;
}

JNIEXPORT jboolean JNICALL Java_org_vehicoule_mediacheck_SafUriGrantCheck_safClose(
        JNIEnv *env, jclass type, jlong handle) {
    (void)env; (void)type;
    bool ok = handle != 0 && vc_saf_close((uint64_t)handle);
    int trap = blood_last_trap_code();
    blood_thread_leave();
    return (ok && !trap) ? JNI_TRUE : JNI_FALSE;
}

// Check 16: Book chapter/layout navigation, video season/episode/cut isolation,
// natural-end resume clearing, and cross-surface music-to-video focus handoff
// across a SQLite v5 cold restart. Returns 0 on full pass, the Blood step code
// on failure, or -1 on trap or bad input.
JNIEXPORT jlong JNICALL Java_org_vehicoule_mediacheck_ChapterEpisodeCheck_chapterEpisodeCheck(
        JNIEnv *env, jclass type, jbyteArray path) {
    (void)type;
    char db[4096];
    if (!copy_path(env, path, db, sizeof(db)) || blood_thread_enter() != 0) return -1;
    int64_t code = vc_chapter_episode_check((const uint8_t *)db, strlen(db));
    int trap = blood_last_trap_code();
    blood_thread_leave();
    return trap ? -1 : (jlong)code;
}
