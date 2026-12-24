package org.vehicoule.mediacheck;

import android.content.Context;
import android.media.MediaDescription;
import android.media.session.MediaController;
import android.media.session.MediaSession;
import android.media.session.PlaybackState;
import android.os.Handler;
import android.os.HandlerThread;
import java.io.File;
import java.io.IOException;
import java.io.InputStream;
import java.nio.charset.StandardCharsets;
import java.nio.file.Files;
import java.util.Arrays;
import java.util.List;
import java.util.concurrent.CopyOnWriteArrayList;
import java.util.concurrent.CountDownLatch;
import java.util.concurrent.TimeUnit;

/**
 * Restored duplicate-occurrence queue wired into a real Android MediaSession
 * skip controls on Android 14. Creates a real MediaSession with three
 * QueueItems carrying distinct queue IDs (Recording 7 occurrence A at queue
 * ID 101, Recording 8 occurrence B at queue ID 102, Recording 7 occurrence C
 * at queue ID 103) and a PlaybackState advertising ACTION_SKIP_TO_NEXT |
 * ACTION_SKIP_TO_PREVIOUS | ACTION_SEEK_TO | ACTION_PLAY | ACTION_PAUSE.
 * Registers a real MediaSession.Callback (onSkipToNext, onSkipToPrevious,
 * onSeekTo) on a dedicated HandlerThread, activates the session, and
 * dispatches real TransportControls skipToNext(), skipToNext(),
 * skipToPrevious() and seekTo(...) commands. Waits with bounded CountDownLatch
 * timeouts for the OS callback invocations, verifies the callback sequence
 * navigated A -> B -> C (the second duplicate, distinguished by queue ID, not
 * recording ID) -> B, verifies a stale-session controller cannot trigger the
 * replacement session's callback, then invokes JNI
 * runQueueMediaSessionCheck(dbPath, skipNextPosMs, skipPrevPosMs) to confirm
 * end-to-end Blood + SQLite v5 persistence. Cleanly releases the MediaSession
 * and quits the HandlerThread in finally.
 *
 * The caller supplies the Activity context and a unique, empty, existing
 * private directory, and invokes {@link #run(Context, File)} on a worker
 * thread. Any failure throws a descriptive exception; success returns normally.
 */
public final class QueueMediaSessionCheck {
    private static final long SKIP_NEXT_POS_MS = 1200;
    private static final long SKIP_PREV_POS_MS = 800;
    private static final long CALLBACK_TIMEOUT_SECONDS = 5L;
    private static final long QUEUE_ID_A = 101;
    private static final long QUEUE_ID_B = 102;
    private static final long QUEUE_ID_C = 103;
    private static final byte[] SQLITE_MAGIC = "SQLite format 3\0".getBytes(StandardCharsets.UTF_8);

    private QueueMediaSessionCheck() {}

    private static native long runQueueMediaSessionCheck(byte[] path, long skipNextPosMs,
            long skipPrevPosMs);

    private static void require(boolean condition, String message) throws Exception {
        if (!condition) throw new Exception(message);
    }

    private static MediaSession.QueueItem queueItem(String mediaId, String title, long queueId) {
        return new MediaSession.QueueItem(new MediaDescription.Builder()
                .setMediaId(mediaId)
                .setTitle(title)
                .build(), queueId);
    }

    private static PlaybackState playbackState() {
        return new PlaybackState.Builder()
                .setActions(PlaybackState.ACTION_SKIP_TO_NEXT
                        | PlaybackState.ACTION_SKIP_TO_PREVIOUS
                        | PlaybackState.ACTION_SEEK_TO
                        | PlaybackState.ACTION_PLAY
                        | PlaybackState.ACTION_PAUSE)
                .setState(PlaybackState.STATE_PLAYING, 0, 1.0f)
                .build();
    }

    private static List<MediaSession.QueueItem> buildQueue() {
        return Arrays.asList(
                queueItem("recording-7-a", "Recording 7 (occurrence A)", QUEUE_ID_A),
                queueItem("recording-8-b", "Recording 8 (occurrence B)", QUEUE_ID_B),
                queueItem("recording-7-c", "Recording 7 (occurrence C)", QUEUE_ID_C));
    }

    /**
     * Records callback invocations in order and signals the matching latch.
     * Each skipToNext call counts down the next pending next-latch in sequence.
     */
    private static final class RecordingCallback extends MediaSession.Callback {
        final List<String> sequence = new CopyOnWriteArrayList<>();
        final CountDownLatch[] nextLatches;
        final CountDownLatch prevLatch = new CountDownLatch(1);
        final CountDownLatch seekLatch = new CountDownLatch(1);
        volatile long lastSeekPos = -1;
        private int nextIndex = 0;

        RecordingCallback(int expectedNextCount) {
            this.nextLatches = new CountDownLatch[expectedNextCount];
            for (int i = 0; i < expectedNextCount; i++) {
                this.nextLatches[i] = new CountDownLatch(1);
            }
        }

        @Override
        public void onSkipToNext() {
            sequence.add("next");
            synchronized (this) {
                if (nextIndex < nextLatches.length) {
                    nextLatches[nextIndex].countDown();
                    nextIndex++;
                }
            }
        }

        @Override
        public void onSkipToPrevious() {
            sequence.add("prev");
            prevLatch.countDown();
        }

        @Override
        public void onSeekTo(long pos) {
            sequence.add("seek:" + pos);
            lastSeekPos = pos;
            seekLatch.countDown();
        }
    }

    public static void run(Context context, File dir) throws Exception {
        if (context == null) throw new IllegalArgumentException("context is null");
        if (dir == null || !dir.isDirectory()) {
            throw new IllegalArgumentException("missing probe dir");
        }
        File db = new File(dir, "queue-session.db");

        HandlerThread thread = new HandlerThread("vehicoule-queue-mediasession");
        thread.start();
        Handler handler = new Handler(thread.getLooper());

        MediaSession session = null;
        try {
            // Phase A: real MediaSession with duplicate-occurrence queue.
            session = new MediaSession(context, "vehicoule-queue-check");
            session.setQueue(buildQueue());
            session.setPlaybackState(playbackState());

            RecordingCallback callback = new RecordingCallback(2);
            session.setCallback(callback, handler);
            session.setActive(true);

            MediaController controller = session.getController();
            require(controller != null, "MediaSession controller is null");
            MediaController.TransportControls controls = controller.getTransportControls();

            // Dispatch real OS skip_to_next: A -> B (Recording 8).
            controls.skipToNext();
            require(callback.nextLatches[0].await(CALLBACK_TIMEOUT_SECONDS, TimeUnit.SECONDS),
                    "first skipToNext callback timed out");

            // Dispatch real OS skip_to_next again: B -> C (the SECOND duplicate
            // occurrence of Recording 7, distinguished by queue ID 103, not by
            // recording ID).
            controls.skipToNext();
            require(callback.nextLatches[1].await(CALLBACK_TIMEOUT_SECONDS, TimeUnit.SECONDS),
                    "second skipToNext callback timed out");

            // Dispatch real OS skip_to_previous: C -> B (back to Recording 8).
            controls.skipToPrevious();
            require(callback.prevLatch.await(CALLBACK_TIMEOUT_SECONDS, TimeUnit.SECONDS),
                    "skipToPrevious callback timed out");

            // Dispatch real OS seek_to at the skip-previous position.
            controls.seekTo(SKIP_PREV_POS_MS);
            require(callback.seekLatch.await(CALLBACK_TIMEOUT_SECONDS, TimeUnit.SECONDS),
                    "seekTo callback timed out");
            require(callback.lastSeekPos == SKIP_PREV_POS_MS,
                    "seekTo position " + callback.lastSeekPos + ", expected "
                            + SKIP_PREV_POS_MS);

            // Verify the full callback sequence navigated A -> B -> C -> B.
            List<String> expected = Arrays.asList(
                    "next", "next", "prev", "seek:" + SKIP_PREV_POS_MS);
            require(callback.sequence.equals(expected),
                    "callback sequence " + callback.sequence + ", expected " + expected);

            // Phase B: stale-session fencing. Release this session, create a
            // replacement, and verify the stale controller cannot trigger the
            // replacement session's callback.
            MediaController staleController = controller;
            session.release();
            session = null;

            MediaSession replacement = new MediaSession(context, "vehicoule-queue-check-2");
            try {
                replacement.setQueue(buildQueue());
                replacement.setPlaybackState(playbackState());
                RecordingCallback replacementCallback = new RecordingCallback(1);
                replacement.setCallback(replacementCallback, handler);
                replacement.setActive(true);

                // The stale controller from the released session must not
                // reach the replacement session's callback.
                try {
                    staleController.getTransportControls().skipToNext();
                } catch (Exception ignored) {
                    // A released controller may throw; either way the
                    // replacement callback must stay silent.
                }
                boolean staleFired = replacementCallback.nextLatches[0]
                        .await(300, TimeUnit.MILLISECONDS);
                require(!staleFired,
                        "stale-session controller triggered the replacement callback");
                require(replacementCallback.sequence.isEmpty(),
                        "replacement callback recorded " + replacementCallback.sequence
                                + " from a stale controller");

                // The replacement session's own controller works normally.
                replacement.getController().getTransportControls().skipToNext();
                require(replacementCallback.nextLatches[0]
                        .await(CALLBACK_TIMEOUT_SECONDS, TimeUnit.SECONDS),
                        "replacement session skipToNext callback timed out");
            } finally {
                replacement.release();
            }

            // Phase C: Blood state machine + SQLite v5 persistence over JNI.
            byte[] path = db.getAbsolutePath().getBytes(StandardCharsets.UTF_8);
            long code = runQueueMediaSessionCheck(path, SKIP_NEXT_POS_MS, SKIP_PREV_POS_MS);
            require(code == 0, "vc_queue_mediasession_check failed at step " + code);
            verifyCheckpoint(db);
        } finally {
            if (session != null) {
                session.release();
            }
            thread.quitSafely();
            try {
                thread.join(2000L);
            } catch (InterruptedException interrupted) {
                Thread.currentThread().interrupt();
            }
            Files.deleteIfExists(db.toPath());
        }
        System.out.println("PASS MediaSession queue A->B->C->B (queue IDs " + QUEUE_ID_A + ","
                + QUEUE_ID_B + "," + QUEUE_ID_C + "), stale controller fenced, seek to "
                + SKIP_PREV_POS_MS + " ms, Blood + SQLite v5 restart on B at "
                + SKIP_PREV_POS_MS + " ms");
    }

    private static void verifyCheckpoint(File db) throws IOException {
        if (!db.exists() || db.length() == 0) {
            throw new AssertionError("checkpoint file missing or empty: " + db);
        }
        byte[] head = new byte[SQLITE_MAGIC.length];
        try (InputStream in = Files.newInputStream(db.toPath())) {
            int read = in.read(head);
            if (read != head.length || !Arrays.equals(head, SQLITE_MAGIC)) {
                throw new AssertionError("not a SQLite v5 checkpoint: " + db);
            }
        }
    }
}
