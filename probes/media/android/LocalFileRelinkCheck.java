package org.vehicoule.mediacheck;

import android.media.MediaExtractor;
import android.media.MediaFormat;
import android.system.Os;
import java.io.BufferedOutputStream;
import java.io.File;
import java.io.FileOutputStream;
import java.io.IOException;
import java.io.OutputStream;
import java.nio.ByteBuffer;
import java.nio.ByteOrder;
import java.nio.charset.StandardCharsets;
import java.nio.file.Files;

/**
 * Verifies real Linux POSIX file-permission revocation (chmod 0000 -> EACCES),
 * file move, permission restoration and Blood app.LocalFiles relinking without
 * losing saved/favorite library state across a SQLite v5 restart.
 */
public final class LocalFileRelinkCheck {
    private static final int RATE = 44100;
    private static final int CHANNELS = 2;
    private static final int FRAME_BYTES = CHANNELS * 2;
    private static final int FRAMES = RATE / 4;
    private static final String BOOK_TEXT =
            "Chapitre 1 — Sillage et mémoire.\nLigne 日本語 — passage vérifié.\n";

    private static final long KIND_TRACK = 1L;
    private static final long KIND_BOOK = 2L;

    private LocalFileRelinkCheck() {}

    private static native long relinkOpen(long session);
    private static native boolean relinkVerify(long handle, long fileId, long kind);
    private static native boolean relinkRevoke(long handle, long fileId, long kind);
    private static native long relinkResolved(long handle, long kind);
    private static native boolean relinkIsFavorite(long handle, long kind);
    private static native boolean relinkSave(long handle, byte[] path);
    private static native boolean relinkClose(long handle);
    private static native boolean relinkRestoreCheck(byte[] path);

    public static void run(File dir) throws Exception {
        if (dir == null || !dir.isDirectory()) {
            throw new IllegalArgumentException("missing probe directory");
        }
        File track = new File(dir, "track.wav");
        File book = new File(dir, "book.txt");
        File movedDir = new File(dir, "moved");
        File movedTrack = new File(movedDir, "track.wav");
        File movedBook = new File(movedDir, "book.txt");
        File db = new File(dir, "relink.db");
        byte[] dbBytes = db.getAbsolutePath().getBytes(StandardCharsets.UTF_8);

        try {
            writeWav(track);
            Files.write(book.toPath(), BOOK_TEXT.getBytes(StandardCharsets.UTF_8));
            verifyAudioReadable(track);
            verifyBookReadable(book);

            long handle = relinkOpen(1L);
            require(handle != 0, "vc_relink_open failed");
            try {
                // 1. Register verified original local file handles in Blood app.LocalFiles.
                require(relinkVerify(handle, 1L, KIND_TRACK), "initial track verify failed");
                require(relinkVerify(handle, 3L, KIND_BOOK), "initial book verify failed");
                require(relinkResolved(handle, KIND_TRACK) == 1L, "track handle not resolved");
                require(relinkResolved(handle, KIND_BOOK) == 3L, "book handle not resolved");
                require(relinkIsFavorite(handle, KIND_TRACK), "track favorite missing");
                require(relinkIsFavorite(handle, KIND_BOOK), "book favorite missing");

                // 2. Revoke OS read permissions (chmod 0000) while files stay at original paths.
                Os.chmod(track.getAbsolutePath(), 0);
                Os.chmod(book.getAbsolutePath(), 0);
                require(track.exists() && book.exists(), "revoked files unexpectedly missing");
                expectAudioDenied(track, "revoked original track");
                expectBookDenied(book, "revoked original book");

                // 3. Remove handles in Blood; stale verification is refused and favorites remain.
                require(relinkRevoke(handle, 1L, KIND_TRACK), "track revoke check failed");
                require(relinkRevoke(handle, 3L, KIND_BOOK), "book revoke check failed");
                require(relinkResolved(handle, KIND_TRACK) == 0L, "revoked track still resolved");
                require(relinkResolved(handle, KIND_BOOK) == 0L, "revoked book still resolved");
                require(relinkIsFavorite(handle, KIND_TRACK), "track favorite lost on revoke");
                require(relinkIsFavorite(handle, KIND_BOOK), "book favorite lost on revoke");

                // 4. Move the revoked files to a new directory; reading stays refused until chmod 0644.
                require(movedDir.mkdir(), "could not create moved directory");
                Files.move(track.toPath(), movedTrack.toPath());
                Files.move(book.toPath(), movedBook.toPath());
                expectAudioDenied(movedTrack, "moved revoked track");
                expectBookDenied(movedBook, "moved revoked book");

                // 5. Restore read permission on the moved files, verify content and relink in Blood.
                Os.chmod(movedTrack.getAbsolutePath(), 0644);
                Os.chmod(movedBook.getAbsolutePath(), 0644);
                verifyAudioReadable(movedTrack);
                verifyBookReadable(movedBook);

                require(relinkVerify(handle, 2L, KIND_TRACK), "relink track verify failed");
                require(relinkVerify(handle, 4L, KIND_BOOK), "relink book verify failed");
                require(relinkResolved(handle, KIND_TRACK) == 2L, "relinked track handle mismatch");
                require(relinkResolved(handle, KIND_BOOK) == 4L, "relinked book handle mismatch");
                require(relinkIsFavorite(handle, KIND_TRACK), "track favorite lost on relink");
                require(relinkIsFavorite(handle, KIND_BOOK), "book favorite lost on relink");

                // 6. Save SQLite v5 checkpoint.
                require(relinkSave(handle, dbBytes), "relinkSave failed");
            } finally {
                if (!relinkClose(handle)) {
                    throw new AssertionError("vc_relink_close failed");
                }
            }

            // 7. Reopen SQLite v5 in a fresh Blood session: favorites survive, handles require re-verification.
            require(relinkRestoreCheck(dbBytes), "relinkRestoreCheck failed");
            verifyAudioReadable(movedTrack);
            verifyBookReadable(movedBook);
        } finally {
            restoreAndDelete(track);
            restoreAndDelete(book);
            restoreAndDelete(movedTrack);
            restoreAndDelete(movedBook);
            if (movedDir.exists()) {
                movedDir.delete();
            }
        }
    }

    private static void restoreAndDelete(File file) {
        if (!file.exists()) return;
        try {
            Os.chmod(file.getAbsolutePath(), 0644);
        } catch (Exception ignored) {}
        file.delete();
    }

    private static void verifyAudioReadable(File file) throws Exception {
        MediaExtractor extractor = new MediaExtractor();
        try {
            extractor.setDataSource(file.getAbsolutePath());
            require(extractor.getTrackCount() == 1, "unexpected track count in " + file.getName());
            MediaFormat format = extractor.getTrackFormat(0);
            require("audio/raw".equals(format.getString(MediaFormat.KEY_MIME)),
                    "unexpected mime in " + file.getName());
            require(format.getInteger(MediaFormat.KEY_SAMPLE_RATE) == RATE, "rate mismatch");
            require(format.getInteger(MediaFormat.KEY_CHANNEL_COUNT) == CHANNELS, "channels mismatch");
        } finally {
            extractor.release();
        }
    }

    private static void expectAudioDenied(File file, String label) throws Exception {
        MediaExtractor extractor = new MediaExtractor();
        try {
            extractor.setDataSource(file.getAbsolutePath());
        } catch (IOException | SecurityException expected) {
            return;
        } finally {
            extractor.release();
        }
        throw new AssertionError("MediaExtractor unexpectedly opened " + label);
    }

    private static void verifyBookReadable(File file) throws Exception {
        String actual = new String(Files.readAllBytes(file.toPath()), StandardCharsets.UTF_8);
        require(BOOK_TEXT.equals(actual), "book content mismatch");
    }

    private static void expectBookDenied(File file, String label) throws Exception {
        try {
            Files.readAllBytes(file.toPath());
        } catch (IOException | SecurityException expected) {
            return;
        }
        throw new AssertionError("Files.readAllBytes unexpectedly opened " + label);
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

    private static void require(boolean condition, String message) {
        if (!condition) {
            throw new AssertionError(message);
        }
    }
}
