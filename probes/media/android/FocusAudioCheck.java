package org.vehicoule.mediacheck;

import android.content.Context;
import android.media.AudioAttributes;
import android.media.AudioFocusRequest;
import android.media.AudioFormat;
import android.media.AudioManager;
import android.media.AudioTrack;
import android.os.Handler;
import android.os.HandlerThread;
import java.io.File;
import java.nio.ByteBuffer;
import java.nio.ByteOrder;
import java.nio.charset.StandardCharsets;
import java.util.concurrent.LinkedBlockingQueue;
import java.util.concurrent.TimeUnit;

/**
 * Exercises real Android AudioManager focus arbitration and AudioTrack PCM playback
 * against Blood's app.AudioFocus and seek-fenced position state machine:
 * - ducking and restore on transient-may-duck focus loss
 * - pause and auto-resume on transient focus loss
 * - manual pause during transient loss blocking auto-resume on focus gain
 * - stale focus callbacks from a retired load ignored after load replacement
 * - seek-ID capture at sample time rejecting delayed pre-seek, untagged and stale-load samples
 * - permanent focus loss stopping playback and ignoring later focus gain
 * - SQLite v5 save and restore in a fresh Blood session.
 */
public final class FocusAudioCheck {
    private static final int RATE = 44100;
    private static final int CHANNELS = 2;
    private static final int FRAME_BYTES = CHANNELS * 2;
    private static final long FOCUS_TIMEOUT_SECONDS = 5L;

    private static final int EVENT_STARTED = 1;
    private static final int EVENT_MANUAL_PAUSE = 2;
    private static final int EVENT_GAINED = 4;
    private static final int EVENT_LOST_TRANSIENT = 5;
    private static final int EVENT_LOST_DUCK = 6;
    private static final int EVENT_LOST_PERMANENT = 7;

    private static final int DECISION_NONE = 0;
    private static final int DECISION_PAUSE = 1;
    private static final int DECISION_RESUME = 2;
    private static final int DECISION_DUCK = 3;
    private static final int DECISION_RESTORE = 4;
    private static final int DECISION_STOP = 5;

    private FocusAudioCheck() {}

    private static native long liveOpen(long session);
    private static native long liveNewLoad(long handle);
    private static native int liveFocus(long handle, long loadSerial, int event);
    private static native long liveSeekStart(long handle, long loadSerial, long targetMs);
    private static native boolean liveSeekConfirm(long handle, long seekId, long actualMs);
    private static native boolean liveSample(long handle, long loadSerial, long seekId, long ms);
    private static native long livePosition(long handle);
    private static native long liveSave(long handle, byte[] path);
    private static native boolean liveClose(long handle);

    public static void run(Context context, File dir) throws Exception {
        if (context == null) throw new IllegalArgumentException("context is null");
        if (dir == null || !dir.isDirectory()) throw new IllegalArgumentException("missing probe dir");

        AudioManager audioManager = (AudioManager) context.getSystemService(Context.AUDIO_SERVICE);
        if (audioManager == null) throw new AssertionError("AudioManager unavailable");

        HandlerThread focusThread = new HandlerThread("vehicoule-audio-focus");
        focusThread.start();
        Handler focusHandler = new Handler(focusThread.getLooper());
        LinkedBlockingQueue<Integer> primaryEvents = new LinkedBlockingQueue<>();

        AudioManager.OnAudioFocusChangeListener primaryListener = primaryEvents::offer;
        AudioManager.OnAudioFocusChangeListener competitorListener = focusChange -> {};

        AudioAttributes mediaAttrs = new AudioAttributes.Builder()
                .setUsage(AudioAttributes.USAGE_MEDIA)
                .setContentType(AudioAttributes.CONTENT_TYPE_MUSIC)
                .build();
        AudioAttributes guidanceAttrs = new AudioAttributes.Builder()
                .setUsage(AudioAttributes.USAGE_ASSISTANCE_NAVIGATION_GUIDANCE)
                .setContentType(AudioAttributes.CONTENT_TYPE_SPEECH)
                .build();
        AudioAttributes callAttrs = new AudioAttributes.Builder()
                .setUsage(AudioAttributes.USAGE_VOICE_COMMUNICATION)
                .setContentType(AudioAttributes.CONTENT_TYPE_SPEECH)
                .build();

        // Setting willPauseWhenDucked(true) instructs Android 8+ MediaFocusControl to
        // deliver AUDIOFOCUS_LOSS_TRANSIENT_CAN_DUCK to our listener instead of silently
        // auto-ducking in the framework, letting Blood own the Duck/Restore decision.
        AudioFocusRequest primaryRequest = new AudioFocusRequest.Builder(AudioManager.AUDIOFOCUS_GAIN)
                .setAudioAttributes(mediaAttrs)
                .setWillPauseWhenDucked(true)
                .setAcceptsDelayedFocusGain(false)
                .setOnAudioFocusChangeListener(primaryListener, focusHandler)
                .build();
        AudioFocusRequest duckRequest = new AudioFocusRequest.Builder(
                AudioManager.AUDIOFOCUS_GAIN_TRANSIENT_MAY_DUCK)
                .setAudioAttributes(guidanceAttrs)
                .setOnAudioFocusChangeListener(competitorListener, focusHandler)
                .build();
        AudioFocusRequest transientRequest = new AudioFocusRequest.Builder(
                AudioManager.AUDIOFOCUS_GAIN_TRANSIENT)
                .setAudioAttributes(callAttrs)
                .setOnAudioFocusChangeListener(competitorListener, focusHandler)
                .build();
        AudioFocusRequest permanentRequest = new AudioFocusRequest.Builder(
                AudioManager.AUDIOFOCUS_GAIN)
                .setAudioAttributes(mediaAttrs)
                .setOnAudioFocusChangeListener(competitorListener, focusHandler)
                .build();

        int minBuffer = AudioTrack.getMinBufferSize(
                RATE, AudioFormat.CHANNEL_OUT_STEREO, AudioFormat.ENCODING_PCM_16BIT);
        require(minBuffer > 0, "AudioTrack.getMinBufferSize failed: " + minBuffer);
        int bufferBytes = Math.max(minBuffer, RATE * FRAME_BYTES / 5);

        AudioTrack track = new AudioTrack.Builder()
                .setAudioAttributes(mediaAttrs)
                .setAudioFormat(new AudioFormat.Builder()
                        .setSampleRate(RATE)
                        .setEncoding(AudioFormat.ENCODING_PCM_16BIT)
                        .setChannelMask(AudioFormat.CHANNEL_OUT_STEREO)
                        .build())
                .setBufferSizeInBytes(bufferBytes)
                .setTransferMode(AudioTrack.MODE_STREAM)
                .build();
        require(track.getState() == AudioTrack.STATE_INITIALIZED, "AudioTrack failed to initialize");

        File db = new File(dir, "resume-1.db");
        byte[] dbBytes = db.getAbsolutePath().getBytes(StandardCharsets.UTF_8);

        try {
            long handle = liveOpen(1);
            require(handle != 0, "vc_live_open failed");
            try {
                float[] volume = new float[] { 1.0f };
                long load1 = liveNewLoad(handle);
                require(load1 == 1, "expected first load serial 1, got " + load1);

                // 1. Grant primary focus and start real AudioTrack PCM playback.
                int grant = audioManager.requestAudioFocus(primaryRequest);
                require(grant == AudioManager.AUDIOFOCUS_REQUEST_GRANTED,
                        "primary focus denied: " + grant);
                primaryEvents.clear();
                track.play();
                require(track.getPlayState() == AudioTrack.PLAYSTATE_PLAYING, "track not playing");
                writePcm(track, 0, RATE / 20);
                require(liveFocus(handle, load1, EVENT_STARTED) == DECISION_NONE,
                        "Started should return None");

                // 2. Real transient-may-duck loss -> Blood Duck -> AudioTrack ducked -> Restore.
                require(audioManager.requestAudioFocus(duckRequest)
                        == AudioManager.AUDIOFOCUS_REQUEST_GRANTED, "duck competitor denied");
                int duckChange = awaitFocusChange(
                        primaryEvents, AudioManager.AUDIOFOCUS_LOSS_TRANSIENT_CAN_DUCK, "duck loss");
                int duckDecision = liveFocus(handle, load1, mapFocusEvent(duckChange));
                require(duckDecision == DECISION_DUCK, "expected Duck, got " + duckDecision);
                applyDecision(track, duckDecision, volume);
                require(volume[0] == 0.2f && track.getPlayState() == AudioTrack.PLAYSTATE_PLAYING,
                        "track should keep playing at ducked volume");
                writePcm(track, RATE / 20, RATE / 40);

                require(audioManager.abandonAudioFocusRequest(duckRequest)
                        == AudioManager.AUDIOFOCUS_REQUEST_GRANTED, "duck abandon failed");
                int restoreChange = awaitFocusChange(
                        primaryEvents, AudioManager.AUDIOFOCUS_GAIN, "duck restore");
                int restoreDecision = liveFocus(handle, load1, mapFocusEvent(restoreChange));
                require(restoreDecision == DECISION_RESTORE,
                        "expected Restore, got " + restoreDecision);
                applyDecision(track, restoreDecision, volume);
                require(volume[0] == 1.0f && track.getPlayState() == AudioTrack.PLAYSTATE_PLAYING,
                        "track volume should restore to 1.0");

                // 3. Real transient loss -> Blood Pause -> regain -> Blood Resume.
                require(audioManager.requestAudioFocus(transientRequest)
                        == AudioManager.AUDIOFOCUS_REQUEST_GRANTED, "transient competitor denied");
                int pauseChange = awaitFocusChange(
                        primaryEvents, AudioManager.AUDIOFOCUS_LOSS_TRANSIENT, "transient pause");
                int pauseDecision = liveFocus(handle, load1, mapFocusEvent(pauseChange));
                require(pauseDecision == DECISION_PAUSE, "expected Pause, got " + pauseDecision);
                applyDecision(track, pauseDecision, volume);
                require(track.getPlayState() == AudioTrack.PLAYSTATE_PAUSED,
                        "track should be paused on transient loss");

                require(audioManager.abandonAudioFocusRequest(transientRequest)
                        == AudioManager.AUDIOFOCUS_REQUEST_GRANTED, "transient abandon failed");
                int resumeChange = awaitFocusChange(
                        primaryEvents, AudioManager.AUDIOFOCUS_GAIN, "transient resume");
                int resumeDecision = liveFocus(handle, load1, mapFocusEvent(resumeChange));
                require(resumeDecision == DECISION_RESUME, "expected Resume, got " + resumeDecision);
                applyDecision(track, resumeDecision, volume);
                require(track.getPlayState() == AudioTrack.PLAYSTATE_PLAYING,
                        "track should resume on focus gain");

                // 4. Manual pause during transient loss blocks auto-resume on focus gain.
                require(audioManager.requestAudioFocus(transientRequest)
                        == AudioManager.AUDIOFOCUS_REQUEST_GRANTED, "second transient denied");
                int pauseChange2 = awaitFocusChange(
                        primaryEvents, AudioManager.AUDIOFOCUS_LOSS_TRANSIENT, "second transient");
                int pauseDecision2 = liveFocus(handle, load1, mapFocusEvent(pauseChange2));
                require(pauseDecision2 == DECISION_PAUSE, "expected Pause on second transient");
                applyDecision(track, pauseDecision2, volume);
                require(liveFocus(handle, load1, EVENT_MANUAL_PAUSE) == DECISION_NONE,
                        "ManualPause should return None");

                require(audioManager.abandonAudioFocusRequest(transientRequest)
                        == AudioManager.AUDIOFOCUS_REQUEST_GRANTED, "second transient abandon failed");
                int blockedGain = awaitFocusChange(
                        primaryEvents, AudioManager.AUDIOFOCUS_GAIN, "gain after manual pause");
                int blockedDecision = liveFocus(handle, load1, mapFocusEvent(blockedGain));
                require(blockedDecision == DECISION_NONE,
                        "expected None after manual pause, got " + blockedDecision);
                require(track.getPlayState() == AudioTrack.PLAYSTATE_PAUSED,
                        "track must remain paused after manual pause");

                // 5. Fresh load ignores stale focus callbacks tagged with load1.
                long load2 = liveNewLoad(handle);
                require(load2 == 2, "expected second load serial 2, got " + load2);
                track.play();
                require(liveFocus(handle, load2, EVENT_STARTED) == DECISION_NONE,
                        "Started on load2 should return None");
                require(liveFocus(handle, load1, EVENT_LOST_TRANSIENT) == DECISION_NONE,
                        "stale load1 transient loss must be ignored");
                require(liveFocus(handle, load1, EVENT_LOST_PERMANENT) == DECISION_NONE,
                        "stale load1 permanent loss must be ignored");
                require(track.getPlayState() == AudioTrack.PLAYSTATE_PLAYING,
                        "load2 should stay playing after stale load1 focus callbacks");

                // 6. Seek-ID capture at sample time rejects delayed pre-seek, untagged and stale samples.
                long seek1 = liveSeekStart(handle, load2, 800);
                require(seek1 == 1, "expected seek1=1, got " + seek1);
                flushAndPlay(track);
                require(liveSeekConfirm(handle, seek1, 800), "seek1 confirm failed");
                require(livePosition(handle) == 800, "position after seek1 != 800");

                // Render 50 ms of real PCM after seek1 and capture sample metadata before seek2.
                writePcm(track, RATE * 800 / 1000, RATE / 20);
                long delayedLoad = load2;
                long delayedSeekId = seek1;
                long delayedMs = 850;

                // Start seek2; the in-flight seek1 sample must be rejected while seek2 is pending.
                long seek2 = liveSeekStart(handle, load2, 1200);
                require(seek2 == 2, "expected seek2=2, got " + seek2);
                require(!liveSample(handle, delayedLoad, delayedSeekId, delayedMs),
                        "pre-seek sample accepted while seek2 pending");
                require(livePosition(handle) == 800, "position mutated while seek2 pending");

                // Confirm seek2 at 1200 ms, then deliver the delayed pre-seek sample.
                flushAndPlay(track);
                require(liveSeekConfirm(handle, seek2, 1200), "seek2 confirm failed");
                require(livePosition(handle) == 1200, "position after seek2 != 1200");
                require(!liveSample(handle, delayedLoad, delayedSeekId, delayedMs),
                        "delayed pre-seek sample accepted after seek2 confirmed");
                require(!liveSample(handle, load2, 0, 100),
                        "untagged sample accepted after confirmed seek");
                require(!liveSample(handle, load1, seek2, 1250),
                        "retired load1 sample accepted with seek2 token");
                require(livePosition(handle) == 1200, "rejected samples mutated position");

                // Render 50 ms of real PCM after seek2 and deliver the seek2-tagged sample.
                writePcm(track, RATE * 1200 / 1000, RATE / 20);
                require(liveSample(handle, load2, seek2, 1250),
                        "seek2-tagged sample rejected");
                require(livePosition(handle) == 1250, "position did not advance to 1250");

                // 7. Real permanent focus loss -> Blood Stop -> AudioTrack stopped; later gain ignored.
                require(audioManager.requestAudioFocus(permanentRequest)
                        == AudioManager.AUDIOFOCUS_REQUEST_GRANTED, "permanent competitor denied");
                int stopChange = awaitFocusChange(
                        primaryEvents, AudioManager.AUDIOFOCUS_LOSS, "permanent loss");
                int stopDecision = liveFocus(handle, load2, mapFocusEvent(stopChange));
                require(stopDecision == DECISION_STOP, "expected Stop, got " + stopDecision);
                applyDecision(track, stopDecision, volume);
                require(track.getPlayState() == AudioTrack.PLAYSTATE_STOPPED,
                        "track should be stopped after permanent loss");
                require(liveFocus(handle, load2, EVENT_GAINED) == DECISION_NONE,
                        "Gained after permanent loss must not auto-resume");

                // 8. Save position to SQLite v5 before closing the live session.
                long saved = liveSave(handle, dbBytes);
                require(saved == 1250, "liveSave returned " + saved + ", expected 1250");
            } finally {
                if (!liveClose(handle)) {
                    throw new AssertionError("vc_live_close failed");
                }
            }

            // Reopen the SQLite v5 checkpoint in a fresh Blood session.
            int restored = Check.resume(dir, 1);
            require(restored == 1250, "restored position " + restored + ", expected 1250");
        } finally {
            try {
                audioManager.abandonAudioFocusRequest(permanentRequest);
            } catch (Exception ignored) {}
            try {
                audioManager.abandonAudioFocusRequest(transientRequest);
            } catch (Exception ignored) {}
            try {
                audioManager.abandonAudioFocusRequest(duckRequest);
            } catch (Exception ignored) {}
            try {
                audioManager.abandonAudioFocusRequest(primaryRequest);
            } catch (Exception ignored) {}
            try {
                track.release();
            } catch (Exception ignored) {}
            focusThread.quitSafely();
            try {
                focusThread.join(2000L);
            } catch (InterruptedException interrupted) {
                Thread.currentThread().interrupt();
            }
        }
    }

    private static int awaitFocusChange(
            LinkedBlockingQueue<Integer> queue, int expected, String label) throws Exception {
        Integer actual = queue.poll(FOCUS_TIMEOUT_SECONDS, TimeUnit.SECONDS);
        if (actual == null) {
            throw new AssertionError("timed out waiting for focus change (" + label + ")");
        }
        if (actual != expected) {
            throw new AssertionError("focus change mismatch for " + label
                    + ": expected " + expected + ", got " + actual);
        }
        return actual;
    }

    private static int mapFocusEvent(int androidFocusChange) {
        switch (androidFocusChange) {
            case AudioManager.AUDIOFOCUS_GAIN:
                return EVENT_GAINED;
            case AudioManager.AUDIOFOCUS_LOSS_TRANSIENT:
                return EVENT_LOST_TRANSIENT;
            case AudioManager.AUDIOFOCUS_LOSS_TRANSIENT_CAN_DUCK:
                return EVENT_LOST_DUCK;
            case AudioManager.AUDIOFOCUS_LOSS:
                return EVENT_LOST_PERMANENT;
            default:
                throw new AssertionError("unexpected Android focus change " + androidFocusChange);
        }
    }

    private static void applyDecision(AudioTrack track, int decision, float[] volumeOut)
            throws Exception {
        switch (decision) {
            case DECISION_NONE:
                return;
            case DECISION_PAUSE:
                track.pause();
                return;
            case DECISION_RESUME:
                track.play();
                return;
            case DECISION_DUCK:
                require(track.setVolume(0.2f) == AudioTrack.SUCCESS, "setVolume(0.2f) failed");
                volumeOut[0] = 0.2f;
                return;
            case DECISION_RESTORE:
                require(track.setVolume(1.0f) == AudioTrack.SUCCESS, "setVolume(1.0f) failed");
                volumeOut[0] = 1.0f;
                return;
            case DECISION_STOP:
                track.stop();
                return;
            default:
                throw new AssertionError("unknown focus decision " + decision);
        }
    }

    private static void flushAndPlay(AudioTrack track) {
        track.pause();
        track.flush();
        track.play();
    }

    private static void writePcm(AudioTrack track, int startFrame, int frameCount) throws Exception {
        byte[] bytes = new byte[frameCount * FRAME_BYTES];
        ByteBuffer pcm = ByteBuffer.wrap(bytes).order(ByteOrder.LITTLE_ENDIAN);
        for (int i = 0; i < frameCount; i++) {
            int frame = startFrame + i;
            double t = (double) frame / RATE;
            for (int ch = 0; ch < CHANNELS; ch++) {
                double phase = (440 + 110 * (double) ch) * t + 60 * t * t;
                // Keep output level gentle on host audio hardware while feeding real non-zero PCM.
                short sample = (short) Math.round(1200 * Math.sin(2 * Math.PI * phase));
                pcm.putShort(sample);
            }
        }
        int offset = 0;
        while (offset < bytes.length) {
            int written = track.write(bytes, offset, bytes.length - offset, AudioTrack.WRITE_BLOCKING);
            require(written > 0, "AudioTrack.write returned " + written);
            offset += written;
        }
    }

    private static void require(boolean condition, String message) throws Exception {
        if (!condition) {
            throw new AssertionError(message);
        }
    }
}
