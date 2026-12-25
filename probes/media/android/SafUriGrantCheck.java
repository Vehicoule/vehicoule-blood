package org.vehicoule.mediacheck;

import android.content.Context;
import android.media.MediaExtractor;
import android.media.MediaFormat;
import android.net.Uri;
import android.os.ParcelFileDescriptor;
import java.io.BufferedOutputStream;
import java.io.File;
import java.io.FileOutputStream;
import java.io.IOException;
import java.io.InputStream;
import java.io.OutputStream;
import java.nio.ByteBuffer;
import java.nio.ByteOrder;
import java.nio.charset.StandardCharsets;
import java.nio.file.Files;
import java.util.Arrays;

/**
 * Verifies the Android ContentProvider URI grant lifecycle end-to-end:
 * generated WAV + UTF-8 book files are served through
 * content://org.vehicoule.mediacheck.docs/... URIs by ProbeDocumentsProvider,
 * which enforces an explicit per-URI grant table in openFile(). The check
 * grants read permission, opens both URIs through real ContentResolver
 * (openFileDescriptor + openInputStream, decoding WAV bytes with
 * MediaExtractor.setDataSource(pfd.getFileDescriptor())), registers handles
 * in Blood via JNI, saves & favorites, sets the 650 ms audio position and the
 * "SAF bookmark" named passage bookmark, and persists to SQLite v5. It then
 * revokes both URI grants (leaving the files on disk untouched), asserts
 * ContentResolver.openFileDescriptor and openInputStream throw
 * SecurityException, and notifies Blood to revoke handles & reject stale
 * verification. Finally it moves the files to new URIs (audio_v2.wav,
 * book_v2.txt), grants read permission for the new URIs, confirms
 * ContentResolver + MediaExtractor read them cleanly, relinks in Blood, and
 * reopens from SQLite v5 to confirm favorites, the 650 ms position and the
 * named bookmark survived while expired handles stay absent until
 * re-verified.
 */
public final class SafUriGrantCheck {
    private static final int RATE = 44100;
    private static final int CHANNELS = 2;
    private static final int FRAME_BYTES = CHANNELS * 2;
    private static final int FRAMES = RATE / 4;
    private static final String BOOK_TEXT =
            "Chapitre 1 — Sillage et mémoire.\nLigne 日本語 — passage vérifié.\n";

    private static final long KIND_TRACK = 1L;
    private static final long KIND_BOOK = 2L;
    private static final long AUDIO_POSITION_MS = 650L;

    private static final String AUDIO_V1 = "audio_v1.wav";
    private static final String BOOK_V1 = "book_v1.txt";
    private static final String AUDIO_V2 = "audio_v2.wav";
    private static final String BOOK_V2 = "book_v2.txt";

    private static final byte[] SQLITE_MAGIC = "SQLite format 3\0".getBytes(StandardCharsets.UTF_8);

    private SafUriGrantCheck() {}

    private static native long safOpen(long session);
    private static native boolean safVerify(long handle, long fileId, long kind);
    private static native boolean safRevoke(long handle, long fileId, long kind);
    private static native long safResolved(long handle, long kind);
    private static native boolean safIsFavorite(long handle, long kind);
    private static native boolean safSetPosition(long handle, long ms);
    private static native boolean safSetBookmark(long handle);
    private static native boolean safCheckBookmark(long handle);
    private static native long safPosition(long handle);
    private static native boolean safSave(long handle, byte[] path);
    private static native boolean safRestoreCheck(byte[] path);
    private static native boolean safClose(long handle);

    private static Uri uri(String docId) {
        return Uri.parse("content://" + ProbeDocumentsProvider.AUTHORITY + "/" + docId);
    }

    public static void run(Context context, File dir) throws Exception {
        if (context == null) throw new IllegalArgumentException("context is null");
        if (dir == null || !dir.isDirectory()) {
            throw new IllegalArgumentException("missing probe dir");
        }
        File staging = new File(dir, "staging");
        if (!staging.mkdir()) throw new IOException("cannot create staging dir");
        File db = new File(dir, "saf-bookmark.db");
        byte[] dbBytes = db.getAbsolutePath().getBytes(StandardCharsets.UTF_8);

        ProbeDocumentsProvider.init(context, staging);

        try {
            // 1. Generate a stereo 44.1 kHz WAV and a UTF-8 book file.
            File audioV1 = new File(staging, AUDIO_V1);
            File bookV1 = new File(staging, BOOK_V1);
            writeWav(audioV1);
            Files.write(bookV1.toPath(), BOOK_TEXT.getBytes(StandardCharsets.UTF_8));

            // 2. Grant read permission for the v1 URIs and open them through
            //    real ContentResolver, decoding WAV via MediaExtractor.
            ProbeDocumentsProvider.grant(AUDIO_V1);
            ProbeDocumentsProvider.grant(BOOK_V1);
            Uri audioUriV1 = uri(AUDIO_V1);
            Uri bookUriV1 = uri(BOOK_V1);
            verifyAudioReadable(context, audioUriV1);
            verifyBookReadable(context, bookUriV1);

            // 3. Register handles in Blood, save & favorite, set position &
            //    named bookmark, persist to SQLite v5.
            long handle = safOpen(1L);
            require(handle != 0, "vc_saf_open failed");
            try {
                require(safVerify(handle, 10L, KIND_TRACK), "initial track verify failed");
                require(safVerify(handle, 11L, KIND_BOOK), "initial book verify failed");
                require(safResolved(handle, KIND_TRACK) == 10L, "track handle not resolved");
                require(safResolved(handle, KIND_BOOK) == 11L, "book handle not resolved");
                require(safIsFavorite(handle, KIND_TRACK), "track favorite missing");
                require(safIsFavorite(handle, KIND_BOOK), "book favorite missing");
                require(safSetPosition(handle, AUDIO_POSITION_MS), "set position failed");
                require(safPosition(handle) == AUDIO_POSITION_MS, "position mismatch");
                require(safSetBookmark(handle), "set bookmark failed");
                require(safCheckBookmark(handle), "bookmark verification failed");
                require(safSave(handle, dbBytes), "safSave failed");
            } finally {
                if (!safClose(handle)) throw new AssertionError("vc_saf_close failed");
            }

            // 4. Revoke both URI grants (files stay on disk untouched).
            //    ContentResolver must throw SecurityException.
            ProbeDocumentsProvider.revoke(AUDIO_V1);
            ProbeDocumentsProvider.revoke(BOOK_V1);
            require(audioV1.exists() && bookV1.exists(), "revoked files unexpectedly missing");
            expectAudioDenied(context, audioUriV1, "revoked audio_v1");
            expectBookDenied(context, bookUriV1, "revoked book_v1");

            // Notify Blood to revoke handles & reject stale verification.
            long handle2 = safOpen(1L);
            require(handle2 != 0, "vc_saf_open (revoke) failed");
            try {
                require(safVerify(handle2, 10L, KIND_TRACK), "re-setup track verify failed");
                require(safVerify(handle2, 11L, KIND_BOOK), "re-setup book verify failed");
                require(safRevoke(handle2, 10L, KIND_TRACK), "track revoke check failed");
                require(safRevoke(handle2, 11L, KIND_BOOK), "book revoke check failed");
                require(safResolved(handle2, KIND_TRACK) == 0L, "revoked track still resolved");
                require(safResolved(handle2, KIND_BOOK) == 0L, "revoked book still resolved");
                require(safIsFavorite(handle2, KIND_TRACK), "track favorite lost on revoke");
                require(safIsFavorite(handle2, KIND_BOOK), "book favorite lost on revoke");
            } finally {
                if (!safClose(handle2)) throw new AssertionError("vc_saf_close (revoke) failed");
            }

            // 5. Move files to new URIs, grant read permission, confirm
            //    ContentResolver + MediaExtractor read them cleanly, relink
            //    in Blood, and reopen from SQLite v5.
            File audioV2 = new File(staging, AUDIO_V2);
            File bookV2 = new File(staging, BOOK_V2);
            Files.move(audioV1.toPath(), audioV2.toPath());
            Files.move(bookV1.toPath(), bookV2.toPath());

            // Reading the old URIs still fails (grants revoked, files moved).
            expectAudioDenied(context, audioUriV1, "moved audio_v1");
            expectBookDenied(context, bookUriV1, "moved book_v1");

            ProbeDocumentsProvider.grant(AUDIO_V2);
            ProbeDocumentsProvider.grant(BOOK_V2);
            Uri audioUriV2 = uri(AUDIO_V2);
            Uri bookUriV2 = uri(BOOK_V2);
            verifyAudioReadable(context, audioUriV2);
            verifyBookReadable(context, bookUriV2);

            long handle3 = safOpen(1L);
            require(handle3 != 0, "vc_saf_open (relink) failed");
            try {
                require(safVerify(handle3, 20L, KIND_TRACK), "relink track verify failed");
                require(safVerify(handle3, 21L, KIND_BOOK), "relink book verify failed");
                require(safResolved(handle3, KIND_TRACK) == 20L, "relinked track handle mismatch");
                require(safResolved(handle3, KIND_BOOK) == 21L, "relinked book handle mismatch");
                require(safIsFavorite(handle3, KIND_TRACK), "track favorite lost on relink");
                require(safIsFavorite(handle3, KIND_BOOK), "book favorite lost on relink");
                require(safSetPosition(handle3, AUDIO_POSITION_MS), "relink set position failed");
                require(safSetBookmark(handle3), "relink set bookmark failed");
                require(safSave(handle3, dbBytes), "relink safSave failed");
            } finally {
                if (!safClose(handle3)) throw new AssertionError("vc_saf_close (relink) failed");
            }

            // 6. Fresh Blood session reopens SQLite v5: favorites, 650 ms
            //    position and "SAF bookmark" survived; expired handles stay
            //    absent until re-verified.
            require(safRestoreCheck(dbBytes), "safRestoreCheck failed");
            verifyAudioReadable(context, audioUriV2);
            verifyBookReadable(context, bookUriV2);
            verifyCheckpoint(db);
        } finally {
            deleteIfExists(new File(staging, AUDIO_V1));
            deleteIfExists(new File(staging, BOOK_V1));
            deleteIfExists(new File(staging, AUDIO_V2));
            deleteIfExists(new File(staging, BOOK_V2));
            staging.delete();
            Files.deleteIfExists(db.toPath());
        }
    }

    private static void deleteIfExists(File file) {
        if (file.exists()) file.delete();
    }

    private static void verifyAudioReadable(Context context, Uri uri) throws Exception {
        try (ParcelFileDescriptor pfd =
                context.getContentResolver().openFileDescriptor(uri, "r")) {
            require(pfd != null, "openFileDescriptor returned null for " + uri);
            MediaExtractor extractor = new MediaExtractor();
            try {
                extractor.setDataSource(pfd.getFileDescriptor());
                require(extractor.getTrackCount() == 1, "unexpected track count for " + uri);
                MediaFormat format = extractor.getTrackFormat(0);
                require("audio/raw".equals(format.getString(MediaFormat.KEY_MIME)),
                        "unexpected mime for " + uri);
                require(format.getInteger(MediaFormat.KEY_SAMPLE_RATE) == RATE, "rate mismatch");
                require(format.getInteger(MediaFormat.KEY_CHANNEL_COUNT) == CHANNELS,
                        "channels mismatch");
            } finally {
                extractor.release();
            }
        }
    }

    private static void expectAudioDenied(Context context, Uri uri, String label)
            throws Exception {
        try (ParcelFileDescriptor pfd =
                context.getContentResolver().openFileDescriptor(uri, "r")) {
            if (pfd != null) {
                MediaExtractor extractor = new MediaExtractor();
                try {
                    extractor.setDataSource(pfd.getFileDescriptor());
                } finally {
                    extractor.release();
                }
            }
        } catch (SecurityException expected) {
            return;
        }
        throw new AssertionError("ContentResolver unexpectedly opened " + label);
    }

    private static void verifyBookReadable(Context context, Uri uri) throws Exception {
        try (InputStream in = context.getContentResolver().openInputStream(uri)) {
            require(in != null, "openInputStream returned null for " + uri);
            byte[] data = readAll(in);
            String actual = new String(data, StandardCharsets.UTF_8);
            require(BOOK_TEXT.equals(actual), "book content mismatch for " + uri);
        }
    }

    private static void expectBookDenied(Context context, Uri uri, String label)
            throws Exception {
        try (InputStream in = context.getContentResolver().openInputStream(uri)) {
            if (in != null) readAll(in);
        } catch (SecurityException expected) {
            return;
        }
        throw new AssertionError("ContentResolver unexpectedly opened " + label);
    }

    private static byte[] readAll(InputStream in) throws IOException {
        java.io.ByteArrayOutputStream out = new java.io.ByteArrayOutputStream();
        byte[] buf = new byte[4096];
        int n;
        while ((n = in.read(buf)) != -1) out.write(buf, 0, n);
        return out.toByteArray();
    }

    private static void writeWav(File file) throws Exception {
        int dataBytes = FRAMES * FRAME_BYTES;
        ByteBuffer header = ByteBuffer.allocate(44).order(ByteOrder.LITTLE_ENDIAN);
        header.put((byte) 'R').put((byte) 'I').put((byte) 'F').put((byte) 'F');
        header.putInt(36 + dataBytes);
        header.put((byte) 'W').put((byte) 'A').put((byte) 'V').put((byte) 'E');
        header.put((byte) 'f').put((byte) 'm').put((byte) 't').put((byte) ' ');
        header.putInt(16);
        header.putShort((short) 1);
        header.putShort((short) CHANNELS);
        header.putInt(RATE);
        header.putInt(RATE * FRAME_BYTES);
        header.putShort((short) FRAME_BYTES);
        header.putShort((short) 16);
        header.put((byte) 'd').put((byte) 'a').put((byte) 't').put((byte) 'a');
        header.putInt(dataBytes);
        try (OutputStream out = new BufferedOutputStream(new FileOutputStream(file))) {
            out.write(header.array());
            ByteBuffer pcm = ByteBuffer.allocate(FRAME_BYTES * 1024).order(ByteOrder.LITTLE_ENDIAN);
            for (int frame = 0; frame < FRAMES; frame++) {
                if (pcm.remaining() < FRAME_BYTES) {
                    out.write(pcm.array(), 0, pcm.position());
                    pcm.clear();
                }
                double t = (double) frame / RATE;
                for (int ch = 0; ch < CHANNELS; ch++) {
                    short s = (short) Math.round(12000 * Math.sin(2 * Math.PI * (440 + 110 * ch) * t));
                    pcm.putShort(s);
                }
            }
            out.write(pcm.array(), 0, pcm.position());
        }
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

    private static void require(boolean condition, String message) {
        if (!condition) throw new AssertionError(message);
    }
}
