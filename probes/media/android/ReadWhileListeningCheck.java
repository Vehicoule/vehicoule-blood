package org.vehicoule.mediacheck;

import android.media.AudioAttributes;
import android.media.AudioFormat;
import android.media.AudioTrack;
import android.graphics.Paint;
import android.text.Layout;
import android.text.StaticLayout;
import android.text.TextPaint;
import java.io.File;
import java.nio.ByteBuffer;
import java.nio.ByteOrder;
import java.nio.charset.CharacterCodingException;
import java.nio.charset.CodingErrorAction;
import java.nio.charset.StandardCharsets;
import java.nio.file.Files;
import java.util.HashSet;
import java.util.Set;
import java.util.concurrent.atomic.AtomicBoolean;
import java.util.concurrent.atomic.AtomicLong;
import java.util.concurrent.atomic.AtomicReference;

/**
 * Verifies live multilingual StaticLayout reflow and named bookmarking while real
 * stereo 44.1 kHz AudioTrack PCM music streams continuously on a background audio
 * thread, followed by SQLite v5 save and independent restoration of both music
 * position and reading passage/bookmark in a fresh Blood session.
 */
public final class ReadWhileListeningCheck {
    private static final int RATE = 44100;
    private static final int CHANNELS = 2;
    private static final int FRAME_BYTES = CHANNELS * 2;
    private static final int CHUNK_FRAMES = RATE / 50; // 20 ms chunks
    private static final float TEXT_SIZE = 20f;
    private static final String ANCHOR_MARKER = "ANCRE";
    private static final String BOOK_SECTION =
            "le renard brun saute par-dessus forêt déjà cœur 日本語 テキスト 猫 窓 "
                    + "النص العربي كتاب قراءة этот текст книга страница der Fuchs grün "
                    + "ANCRE français 日本語 العربية русский 📖 fin.";

    private ReadWhileListeningCheck() {}

    private static native long concurrentOpen(long session);
    private static native boolean concurrentMusicPos(long handle, long ms);
    private static native boolean concurrentMarkReading(long handle, long section, long offset);
    private static native boolean concurrentSave(long handle, byte[] path);
    private static native boolean concurrentClose(long handle);
    private static native boolean concurrentRestoreCheck(
            byte[] path, long expectedMusicMs, long expectedOffset);

    public static void run(File dir) throws Exception {
        if (dir == null || !dir.isDirectory()) {
            throw new IllegalArgumentException("missing probe dir");
        }
        File bookFile = new File(dir, "concurrent-book.txt");
        File db = new File(dir, "concurrent.db");
        byte[] dbBytes = db.getAbsolutePath().getBytes(StandardCharsets.UTF_8);

        byte[] sectionBytes = BOOK_SECTION.getBytes(StandardCharsets.UTF_8);
        Files.write(bookFile.toPath(), sectionBytes);
        int anchorStart = BOOK_SECTION.indexOf(ANCHOR_MARKER);
        require(anchorStart > 0, "anchor marker missing");
        String anchorText = BOOK_SECTION.substring(anchorStart);
        Set<Integer> widths = utf8Widths(anchorText);
        require(widths.contains(2) && widths.contains(3) && widths.contains(4),
                "anchor lacks multibyte UTF-8 sequences: " + widths);
        int byteStart = BOOK_SECTION.substring(0, anchorStart).getBytes(StandardCharsets.UTF_8).length;
        int byteEnd = sectionBytes.length;

        int minBuffer = AudioTrack.getMinBufferSize(
                RATE, AudioFormat.CHANNEL_OUT_STEREO, AudioFormat.ENCODING_PCM_16BIT);
        require(minBuffer > 0, "AudioTrack.getMinBufferSize failed: " + minBuffer);
        int bufferBytes = Math.max(minBuffer, RATE * FRAME_BYTES / 5);

        AudioAttributes attrs = new AudioAttributes.Builder()
                .setUsage(AudioAttributes.USAGE_MEDIA)
                .setContentType(AudioAttributes.CONTENT_TYPE_MUSIC)
                .build();
        AudioTrack track = new AudioTrack.Builder()
                .setAudioAttributes(attrs)
                .setAudioFormat(new AudioFormat.Builder()
                        .setSampleRate(RATE)
                        .setEncoding(AudioFormat.ENCODING_PCM_16BIT)
                        .setChannelMask(AudioFormat.CHANNEL_OUT_STEREO)
                        .build())
                .setBufferSizeInBytes(bufferBytes)
                .setTransferMode(AudioTrack.MODE_STREAM)
                .build();
        require(track.getState() == AudioTrack.STATE_INITIALIZED, "AudioTrack init failed");

        AtomicBoolean streaming = new AtomicBoolean(true);
        AtomicLong framesWritten = new AtomicLong(0);
        AtomicReference<Throwable> audioError = new AtomicReference<>();

        Thread audioThread = new Thread(() -> {
            byte[] pcm = new byte[CHUNK_FRAMES * FRAME_BYTES];
            ByteBuffer buffer = ByteBuffer.wrap(pcm).order(ByteOrder.LITTLE_ENDIAN);
            long frameCursor = 0;
            try {
                while (streaming.get()) {
                    buffer.clear();
                    for (int i = 0; i < CHUNK_FRAMES; i++) {
                        long f = frameCursor + i;
                        short left = (short) Math.round(6000.0 * Math.sin(2.0 * Math.PI * 330.0 * f / RATE));
                        short right = (short) Math.round(6000.0 * Math.sin(2.0 * Math.PI * 440.0 * f / RATE));
                        buffer.putShort(left);
                        buffer.putShort(right);
                    }
                    int written = track.write(pcm, 0, pcm.length, AudioTrack.WRITE_BLOCKING);
                    if (written < 0) {
                        if (streaming.get()) {
                            throw new IllegalStateException("AudioTrack.write returned " + written);
                        }
                        break;
                    }
                    int chunkFrames = written / FRAME_BYTES;
                    frameCursor += chunkFrames;
                    framesWritten.addAndGet(chunkFrames);
                }
            } catch (Throwable t) {
                if (streaming.get()) {
                    audioError.compareAndSet(null, t);
                }
            }
        }, "vehicoule-concurrent-audio");

        TextPaint paint = new TextPaint(Paint.ANTI_ALIAS_FLAG);
        paint.setTextSize(TEXT_SIZE);
        float sectionWidth = paint.measureText(BOOK_SECTION);
        float anchorWidth = paint.measureText(anchorText);
        int narrowWidth = Math.max(1, Math.min(
                Math.round(sectionWidth / 6f), Math.round(anchorWidth / 2f)));
        int wideWidth = Math.round(sectionWidth * 2f) + 1;

        try {
            track.play();
            require(track.getPlayState() == AudioTrack.PLAYSTATE_PLAYING, "AudioTrack not playing");
            audioThread.start();
            awaitFrames(framesWritten, audioError, RATE / 10, 3000L);

            long handle = concurrentOpen(1L);
            require(handle != 0, "vc_concurrent_open failed");
            try {
                require(concurrentMusicPos(handle, 600L), "initial music pos failed");
                long beforeReflowFrames = framesWritten.get();

                // Reflow live at narrow and wide widths while AudioTrack keeps streaming PCM.
                StaticLayout narrow = reflow(BOOK_SECTION, paint, narrowWidth);
                StaticLayout wide = reflow(BOOK_SECTION, paint, wideWidth);
                checkTiling(narrow, BOOK_SECTION.length(), "narrow");
                checkTiling(wide, BOOK_SECTION.length(), "wide");
                require(narrow.getLineCount() > wide.getLineCount(),
                        "reflow widths did not change line count");
                Passage narrowPassage = extract(BOOK_SECTION, narrow, anchorStart, BOOK_SECTION.length());
                Passage widePassage = extract(BOOK_SECTION, wide, anchorStart, BOOK_SECTION.length());
                require(narrowPassage.text.equals(anchorText) && widePassage.text.equals(anchorText),
                        "live reflow altered anchored passage");
                require(narrowPassage.lines >= 2 && widePassage.lines == 1,
                        "expected narrow>=2 lines and wide==1 line, got "
                                + narrowPassage.lines + " and " + widePassage.lines);

                // Prove real AudioTrack playback continued advancing across the reflow.
                awaitFrames(framesWritten, audioError, beforeReflowFrames + RATE / 20, 3000L);
                require(track.getPlayState() == AudioTrack.PLAYSTATE_PLAYING,
                        "AudioTrack stopped during live reflow");
                checkAudioError(audioError);

                // Mark reading passage + bookmark in Blood without disturbing active music.
                require(concurrentMarkReading(handle, 0L, byteStart),
                        "concurrentMarkReading failed");
                require(concurrentMusicPos(handle, 1150L),
                        "post-reflow music pos failed");
                require(track.getPlayState() == AudioTrack.PLAYSTATE_PLAYING,
                        "AudioTrack stopped after reading checkpoint");
                checkAudioError(audioError);

                // Stop live audio cleanly before persisting SQLite v5 checkpoint.
                streaming.set(false);
                track.pause();
                track.flush();
                track.stop();
                audioThread.join(3000L);
                require(!audioThread.isAlive(), "audio feeder thread did not stop");
                checkAudioError(audioError);

                require(concurrentSave(handle, dbBytes), "concurrentSave failed");
            } finally {
                if (!concurrentClose(handle)) {
                    throw new AssertionError("vc_concurrent_close failed");
                }
            }

            // Reopen SQLite v5 in a fresh Blood session and verify music, passage, bookmark and reflow.
            require(concurrentRestoreCheck(dbBytes, 1150L, byteStart),
                    "concurrentRestoreCheck failed");
            byte[] reopened = Files.readAllBytes(bookFile.toPath());
            String reopenedText = decodePrefix(reopened, reopened.length);
            int[] range = utf16Range(reopened, byteStart, byteEnd);
            StaticLayout restoredNarrow = reflow(reopenedText, paint, narrowWidth);
            StaticLayout restoredWide = reflow(reopenedText, paint, wideWidth);
            require(extract(reopenedText, restoredNarrow, range[0], range[0] + range[1])
                    .text.equals(anchorText), "restored narrow reflow mismatch");
            require(extract(reopenedText, restoredWide, range[0], range[0] + range[1])
                    .text.equals(anchorText), "restored wide reflow mismatch");
        } finally {
            streaming.set(false);
            try { track.pause(); } catch (Exception ignored) {}
            try { track.stop(); } catch (Exception ignored) {}
            try { audioThread.join(2000L); } catch (InterruptedException ignored) {}
            track.release();
        }
    }

    private static void awaitFrames(
            AtomicLong framesWritten,
            AtomicReference<Throwable> audioError,
            long targetFrames,
            long timeoutMs) throws Exception {
        long deadline = System.nanoTime() + timeoutMs * 1_000_000L;
        while (framesWritten.get() < targetFrames) {
            checkAudioError(audioError);
            if (System.nanoTime() > deadline) {
                throw new AssertionError(
                        "AudioTrack stalled at " + framesWritten.get() + " < " + targetFrames);
            }
            Thread.sleep(10L);
        }
        checkAudioError(audioError);
    }

    private static void checkAudioError(AtomicReference<Throwable> audioError) throws Exception {
        Throwable error = audioError.get();
        if (error != null) {
            throw new AssertionError("AudioTrack feeder failed: " + error.getMessage(), error);
        }
    }

    private static StaticLayout reflow(String text, TextPaint paint, int width) {
        return StaticLayout.Builder.obtain(text, 0, text.length(), paint, width)
                .setAlignment(Layout.Alignment.ALIGN_NORMAL)
                .setIncludePad(false)
                .build();
    }

    private static void checkTiling(StaticLayout layout, int length, String label) {
        int end = 0;
        for (int i = 0; i < layout.getLineCount(); i++) {
            int start = layout.getLineStart(i);
            require(start == end, label + " reflow gap at " + start + " != " + end);
            end = layout.getLineEnd(i);
        }
        require(end == length, label + " reflow ended at " + end + " of " + length);
    }

    private static final class Passage {
        final String text;
        final int lines;
        Passage(String text, int lines) {
            this.text = text;
            this.lines = lines;
        }
    }

    private static Passage extract(String section, StaticLayout layout, int start, int end) {
        StringBuilder out = new StringBuilder();
        int lines = 0;
        for (int i = 0; i < layout.getLineCount(); i++) {
            int a = Math.max(layout.getLineStart(i), start);
            int b = Math.min(layout.getLineEnd(i), end);
            if (b > a) {
                out.append(section, a, b);
                lines++;
            }
        }
        return new Passage(out.toString(), lines);
    }

    private static Set<Integer> utf8Widths(String s) {
        byte[] bytes = s.getBytes(StandardCharsets.UTF_8);
        Set<Integer> widths = new HashSet<>();
        int i = 0;
        while (i < bytes.length) {
            int b = bytes[i] & 0xFF;
            int w = b < 0x80 ? 1 : b < 0xE0 ? 2 : b < 0xF0 ? 3 : 4;
            widths.add(w);
            i += w;
        }
        return widths;
    }

    private static String decodePrefix(byte[] data, int length) throws CharacterCodingException {
        return StandardCharsets.UTF_8.newDecoder()
                .onMalformedInput(CodingErrorAction.REPORT)
                .onUnmappableCharacter(CodingErrorAction.REPORT)
                .decode(ByteBuffer.wrap(data, 0, length))
                .toString();
    }

    private static int[] utf16Range(byte[] data, int byteStart, int byteEnd)
            throws CharacterCodingException {
        String head = decodePrefix(data, byteStart);
        String full = decodePrefix(data, byteEnd);
        return new int[] { head.length(), full.length() - head.length() };
    }

    private static void require(boolean condition, String message) {
        if (!condition) throw new AssertionError(message);
    }
}
