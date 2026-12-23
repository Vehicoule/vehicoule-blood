package org.vehicoule.mediacheck;

import android.media.AudioFormat;
import android.media.MediaCodec;
import android.media.MediaExtractor;
import android.media.MediaFormat;
import java.io.BufferedInputStream;
import java.io.BufferedOutputStream;
import java.io.File;
import java.io.FileInputStream;
import java.io.FileOutputStream;
import java.io.IOException;
import java.io.InputStream;
import java.io.OutputStream;
import java.nio.ByteBuffer;
import java.nio.ByteOrder;

/**
 * Offline Android audio probe, API 28+. Generates a deterministic stereo PCM
 * WAV, decodes it with platform APIs (MediaExtractor feeding a MediaCodec raw
 * decoder) and verifies every decoded sample against the fixture formula.
 * Exercises a mid-stream seek to 800 ms, deletes the original and resumes from
 * a copy at 800 ms, then checks stream bounds, out-of-range refusal and
 * missing-file refusal. No network, no audio output, no permissions.
 *
 * The caller supplies a unique, empty, existing private directory and invokes
 * {@link #run(File)} on a worker thread. Any failure throws a descriptive
 * exception; success returns normally.
 */
public final class AudioCheck {
    private static final int RATE = 44100;
    private static final int CHANNELS = 2;
    private static final int FRAME_BYTES = CHANNELS * 2;
    private static final int FRAMES = RATE * 2;
    private static final int SEEK_FRAME = RATE * 800 / 1000;
    private static final long DURATION_US = FRAMES * 1000000L / RATE;
    private static final int TOLERANCE = 2;
    private static final long TIMEOUT_US = 10000L;
    private static final long DEADLINE_NS = 60L * 1000L * 1000L * 1000L;

    private AudioCheck() {}

    public static void run(File dir) throws Exception {
        if (dir == null) {
            throw new IllegalArgumentException("probe directory is null");
        }
        if (!dir.isDirectory()) {
            throw new Exception("probe directory does not exist: " + dir);
        }
        String[] entries = dir.list();
        if (entries == null) {
            throw new Exception("cannot list probe directory: " + dir);
        }
        if (entries.length != 0) {
            throw new Exception("probe directory is not empty: " + dir);
        }

        File primary = new File(dir, "primary.wav");
        File copy = new File(dir, "copy.wav");
        File absent = new File(dir, "absent.wav");

        writeFixture(primary);
        copyFile(primary, copy);

        // Full decode: every frame matches the fixture and the stream ends
        // exactly at the last frame, pinning both data bounds.
        try (Decoder full = new Decoder(primary)) {
            int decoded = full.decodeToEnd();
            require(full.startFrame() == 0,
                    "full decode started at frame " + full.startFrame());
            require(decoded == FRAMES,
                    "full decode yielded " + decoded + " frames, expected " + FRAMES);
        }

        // Mid-stream seek: partial decode, seek to 800 ms, decode the rest.
        try (Decoder sought = new Decoder(primary)) {
            int head = sought.decodeFrames(10000);
            // The codec delivers whole buffers. The prefix must end before the seek target.
            require(head >= 10000 && head < SEEK_FRAME, "unexpected decoded prefix " + head);
            sought.seekToFrame(SEEK_FRAME);
            int tail = sought.decodeToEnd();
            int landed = sought.startFrame();
            require(landed >= 0, "seek to 800 ms decoded no frames");
            require(landed == SEEK_FRAME,
                    "seek to 800 ms landed at frame " + landed + ", expected " + SEEK_FRAME);
            require(tail == FRAMES - landed,
                    "decode after seek yielded " + tail + " frames, expected " + (FRAMES - landed));
        }

        // Source loss: the original is deleted and must refuse to open; the
        // copy resumes at 800 ms and decodes the remainder exactly.
        Check.checkpoint(dir, 1, 800);
        if (!primary.delete()) {
            throw new Exception("could not delete " + primary);
        }
        expectRefused(primary, "deleted original");
        try (Decoder resumed = new Decoder(copy)) {
            int ms = Check.resume(dir, 1);
            require(ms == 800, "wrong restored position " + ms);
            resumed.seekToFrame(ms * RATE / 1000);
            int tail = resumed.decodeToEnd();
            int landed = resumed.startFrame();
            require(landed >= 0, "resume on the copy decoded no frames");
            require(landed == SEEK_FRAME,
                    "resume on the copy landed at frame " + landed + ", expected " + SEEK_FRAME);
            require(tail == FRAMES - landed,
                    "resume on the copy yielded " + tail + " frames, expected " + (FRAMES - landed));
        }

        // Upper bound: the last frame position decodes exactly the remainder.
        try (Decoder last = new Decoder(copy)) {
            last.seekToFrame(FRAMES - 1);
            int tail = last.decodeToEnd();
            int landed = last.startFrame();
            require(landed >= 0, "seek to the last frame decoded no frames");
            require(Math.abs(landed - (FRAMES - 1)) <= 1,
                    "seek to the last frame landed at frame " + landed);
            require(tail == FRAMES - landed,
                    "last-frame decode yielded " + tail + " frames, expected " + (FRAMES - landed));
        }

        // End position and beyond: refused, or clamped inside the stream, but
        // never an out-of-range sample.
        checkEndRefusal(copy, false);
        checkEndRefusal(copy, true);

        // Probe argument bounds: out-of-range positions are refused before
        // touching the platform.
        try (Decoder args = new Decoder(copy)) {
            try {
                args.seekToFrame(-1);
                throw new Exception("seekToFrame(-1) was not refused");
            } catch (IllegalArgumentException expected) {
                // Refused, as required.
            }
            try {
                args.seekToFrame(FRAMES + 1);
                throw new Exception("seekToFrame(" + (FRAMES + 1) + ") was not refused");
            } catch (IllegalArgumentException expected) {
                // Refused, as required.
            }
        }

        expectRefused(absent, "missing file");
        System.out.println("PASS stereo WAV, " + FRAMES + " frames, seek, resume from copy at"
                + " 800 ms, bounds and refusal checks");
    }

    /** A seek to the end position or past it must never surface samples at or
     *  beyond the duration. Platforms either refuse the position (no sample)
     *  or clamp it inside the stream; both are verified here. */
    private static void checkEndRefusal(File file, boolean pastEnd) throws Exception {
        String what = pastEnd ? "past-the-end seek" : "end position";
        try (Decoder decoder = new Decoder(file)) {
            if (pastEnd) {
                decoder.seekToUs(DURATION_US + 500000L);
            } else {
                decoder.seekToFrame(FRAMES);
            }
            int tail = decoder.decodeToEnd();
            int landed = decoder.startFrame();
            if (landed < 0) {
                require(tail == 0, what + " decoded " + tail + " frames after refusal");
            } else {
                require(landed < FRAMES, what + " surfaced out-of-bounds frame " + landed);
                require(tail == FRAMES - landed,
                        what + " decoded " + tail + " frames from frame " + landed);
            }
        }
    }

    /** Opening {@code file} must fail with an IOException; anything else fails
     *  the probe. */
    private static void expectRefused(File file, String what) throws Exception {
        Decoder decoder;
        try {
            decoder = new Decoder(file);
        } catch (IOException refused) {
            return;
        }
        decoder.close();
        throw new Exception("opening " + what + " (" + file.getName() + ") was not refused");
    }

    private static void require(boolean condition, String message) throws Exception {
        if (!condition) {
            throw new Exception(message);
        }
    }

    private static int frameAt(long timeUs) {
        return (int) Math.round(timeUs * (double) RATE / 1000000.0);
    }

    // A sweep with distinct left/right channels exposes offsets of whole tone
    // periods. Same fixture formula as the macOS audio probe.
    private static short sample(int frame, int channel) {
        double t = (double) frame / RATE;
        double phase = (440 + 110 * (double) channel) * t + 60 * t * t;
        return (short) Math.round(24000 * Math.sin(2 * Math.PI * phase));
    }

    private static void writeFixture(File file) throws Exception {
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
            ByteBuffer pcm = ByteBuffer.allocate(FRAME_BYTES * 4096).order(ByteOrder.LITTLE_ENDIAN);
            for (int frame = 0; frame < FRAMES; frame++) {
                if (pcm.remaining() < FRAME_BYTES) {
                    out.write(pcm.array(), 0, pcm.position());
                    pcm.clear();
                }
                for (int channel = 0; channel < CHANNELS; channel++) {
                    pcm.putShort(sample(frame, channel));
                }
            }
            out.write(pcm.array(), 0, pcm.position());
        }
        if (file.length() != 44 + dataBytes) {
            throw new Exception("fixture " + file.getName() + " has " + file.length()
                    + " bytes, expected " + (44 + dataBytes));
        }
    }

    private static void copyFile(File from, File to) throws Exception {
        try (InputStream in = new BufferedInputStream(new FileInputStream(from));
                OutputStream out = new BufferedOutputStream(new FileOutputStream(to))) {
            byte[] buffer = new byte[65536];
            for (int n; (n = in.read(buffer)) >= 0; ) {
                out.write(buffer, 0, n);
            }
        }
        if (from.length() != to.length()) {
            throw new Exception("copy " + to.getName() + " has " + to.length()
                    + " bytes, expected " + from.length());
        }
    }

    private static void requireFormat(MediaFormat format, String key, int expected, String name)
            throws Exception {
        if (!format.containsKey(key)) {
            throw new Exception("missing " + key + " in " + name);
        }
        int actual = format.getInteger(key);
        if (actual != expected) {
            throw new Exception(key + " is " + actual + " in " + name + ", expected " + expected);
        }
    }

    /** One file decoded from a position to the end of the stream, verifying
     *  every decoded frame against the fixture. */
    private static final class Decoder implements AutoCloseable {
        private final String name;
        private MediaExtractor extractor;
        private MediaCodec codec;
        private final MediaCodec.BufferInfo info = new MediaCodec.BufferInfo();
        private final byte[] carry = new byte[FRAME_BYTES];
        private int carried;
        private int startFrame = -1;
        private int nextFrame = -1;
        private boolean queuedInput;
        private boolean inputEnded;
        private boolean outputEnded;

        Decoder(File file) throws Exception {
            name = file.getName();
            MediaExtractor newExtractor = new MediaExtractor();
            MediaCodec newCodec = null;
            try {
                try {
                    newExtractor.setDataSource(file.getAbsolutePath());
                } catch (Exception error) {
                    throw new IOException("cannot open " + name + ": " + error.getMessage(), error);
                }
                int track = -1;
                MediaFormat format = null;
                for (int i = 0; i < newExtractor.getTrackCount(); i++) {
                    MediaFormat candidate = newExtractor.getTrackFormat(i);
                    String mime = candidate.getString(MediaFormat.KEY_MIME);
                    if (mime != null && mime.startsWith("audio/")) {
                        track = i;
                        format = candidate;
                        break;
                    }
                }
                if (track < 0 || format == null) {
                    throw new Exception("no audio track in " + name);
                }
                String mime = format.getString(MediaFormat.KEY_MIME);
                if (!"audio/raw".equals(mime)) {
                    throw new Exception("unexpected track type " + mime + " in " + name);
                }
                requireFormat(format, MediaFormat.KEY_SAMPLE_RATE, RATE, name);
                requireFormat(format, MediaFormat.KEY_CHANNEL_COUNT, CHANNELS, name);
                if (format.containsKey(MediaFormat.KEY_PCM_ENCODING)) {
                    requireFormat(format, MediaFormat.KEY_PCM_ENCODING,
                            AudioFormat.ENCODING_PCM_16BIT, name);
                }
                if (format.containsKey(MediaFormat.KEY_DURATION)) {
                    long duration = format.getLong(MediaFormat.KEY_DURATION);
                    if (Math.abs(duration - DURATION_US) > 1000000L / RATE + 1) {
                        throw new Exception("duration is " + duration + " us in " + name
                                + ", expected " + DURATION_US + " us");
                    }
                }
                newExtractor.selectTrack(track);
                try {
                    newCodec = MediaCodec.createDecoderByType(mime);
                } catch (Exception error) {
                    throw new Exception("no raw audio decoder for " + name + ": "
                            + error.getMessage(), error);
                }
                newCodec.configure(format, null, null, 0);
                newCodec.start();
                extractor = newExtractor;
                codec = newCodec;
            } catch (Exception error) {
                if (newCodec != null) {
                    try {
                        newCodec.release();
                    } catch (Exception ignored) {
                        // Best-effort cleanup.
                    }
                }
                try {
                    newExtractor.release();
                } catch (Exception ignored) {
                    // Best-effort cleanup.
                }
                throw error;
            }
        }

        /** Frame index of the first chunk decoded since open or the last
         *  seek, or -1 when nothing has been decoded yet. */
        int startFrame() {
            return startFrame;
        }

        void seekToFrame(int frame) throws Exception {
            if (frame < 0 || frame > FRAMES) {
                throw new IllegalArgumentException(
                        "seek frame " + frame + " outside [0, " + FRAMES + "] for " + name);
            }
            seekToUs(frame * 1000000L / RATE);
        }

        void seekToUs(long timeUs) throws Exception {
            extractor.seekTo(timeUs, MediaExtractor.SEEK_TO_PREVIOUS_SYNC);
            if (queuedInput) {
                codec.flush();
                queuedInput = false;
            }
            carried = 0;
            startFrame = -1;
            nextFrame = -1;
            inputEnded = false;
            outputEnded = false;
        }

        /** Decodes to the end of the stream; returns the frames decoded since
         *  open or the last seek. */
        int decodeToEnd() throws Exception {
            long deadline = System.nanoTime() + DEADLINE_NS;
            while (!outputEnded) {
                pump(deadline);
            }
            if (carried != 0) {
                throw new Exception("stream ended mid-frame in " + name);
            }
            return startFrame < 0 ? 0 : nextFrame - startFrame;
        }

        /** Decodes until {@code count} frames are verified since open or the
         *  last seek; returns the frames actually decoded. */
        int decodeFrames(int count) throws Exception {
            if (count < 0) {
                throw new IllegalArgumentException("negative frame count " + count);
            }
            long deadline = System.nanoTime() + DEADLINE_NS;
            while (!outputEnded && (startFrame < 0 || nextFrame - startFrame < count)) {
                pump(deadline);
            }
            return startFrame < 0 ? 0 : nextFrame - startFrame;
        }

        private void pump(long deadline) throws Exception {
            if (System.nanoTime() > deadline) {
                throw new Exception("decode of " + name + " exceeded its deadline");
            }
            if (!inputEnded) {
                int inputIndex = codec.dequeueInputBuffer(TIMEOUT_US);
                if (inputIndex >= 0) {
                    ByteBuffer input = codec.getInputBuffer(inputIndex);
                    if (input == null) {
                        throw new Exception("no input buffer " + inputIndex + " for " + name);
                    }
                    input.clear();
                    long sampleSize = extractor.getSampleSize();
                    if (sampleSize < 0) {
                        codec.queueInputBuffer(inputIndex, 0, 0, 0L,
                                MediaCodec.BUFFER_FLAG_END_OF_STREAM);
                        inputEnded = true;
                        queuedInput = true;
                    } else {
                        if (sampleSize > input.remaining()) {
                            throw new Exception("sample of " + sampleSize
                                    + " bytes exceeds the input buffer (" + input.remaining()
                                    + " bytes) for " + name);
                        }
                        int size = extractor.readSampleData(input, 0);
                        if (size < 0) {
                            codec.queueInputBuffer(inputIndex, 0, 0, 0L,
                                    MediaCodec.BUFFER_FLAG_END_OF_STREAM);
                            inputEnded = true;
                            queuedInput = true;
                        } else {
                            if (size != sampleSize) {
                                throw new Exception("truncated sample in " + name + ": " + size
                                        + " of " + sampleSize + " bytes");
                            }
                            long timeUs = extractor.getSampleTime();
                            if (timeUs < 0) {
                                throw new Exception("sample without timestamp in " + name);
                            }
                            if (startFrame < 0) {
                                startFrame = frameAt(timeUs);
                                nextFrame = startFrame;
                            }
                            codec.queueInputBuffer(inputIndex, 0, size, timeUs, 0);
                            queuedInput = true;
                            extractor.advance();
                        }
                    }
                }
            }
            int outputIndex = codec.dequeueOutputBuffer(info, TIMEOUT_US);
            if (outputIndex >= 0) {
                try {
                    if (info.size > 0) {
                        ByteBuffer output = codec.getOutputBuffer(outputIndex);
                        if (output == null) {
                            throw new Exception("no output buffer " + outputIndex + " for " + name);
                        }
                        verify(output, info.offset, info.size);
                    }
                } finally {
                    codec.releaseOutputBuffer(outputIndex, false);
                }
                if ((info.flags & MediaCodec.BUFFER_FLAG_END_OF_STREAM) != 0) {
                    outputEnded = true;
                }
            } else if (outputIndex == MediaCodec.INFO_OUTPUT_FORMAT_CHANGED) {
                MediaFormat format = codec.getOutputFormat();
                requireFormat(format, MediaFormat.KEY_SAMPLE_RATE, RATE, name);
                requireFormat(format, MediaFormat.KEY_CHANNEL_COUNT, CHANNELS, name);
                if (format.containsKey(MediaFormat.KEY_PCM_ENCODING)) {
                    requireFormat(format, MediaFormat.KEY_PCM_ENCODING,
                            AudioFormat.ENCODING_PCM_16BIT, name);
                }
            }
        }

        /** Verifies decoded PCM bytes against the fixture, carrying partial
         *  frames across output buffer boundaries. */
        private void verify(ByteBuffer output, int offset, int size) throws Exception {
            if (nextFrame < 0) {
                throw new Exception("decoded output before any input in " + name);
            }
            if (offset < 0 || size < 0 || offset + size > output.capacity()) {
                throw new Exception("bad output range " + offset + "+" + size + " for " + name);
            }
            byte[] data = new byte[carried + size];
            System.arraycopy(carry, 0, data, 0, carried);
            output.limit(offset + size);
            output.position(offset);
            output.get(data, carried, size);
            ByteBuffer pcm = ByteBuffer.wrap(data).order(ByteOrder.LITTLE_ENDIAN);
            int frames = data.length / FRAME_BYTES;
            for (int i = 0; i < frames; i++) {
                int frame = nextFrame + i;
                if (frame >= FRAMES) {
                    throw new Exception("decoded past the end at frame " + frame + " in " + name);
                }
                for (int channel = 0; channel < CHANNELS; channel++) {
                    short actual = pcm.getShort(i * FRAME_BYTES + channel * 2);
                    short expected = sample(frame, channel);
                    if (Math.abs((int) actual - (int) expected) > TOLERANCE) {
                        throw new Exception("sample mismatch in " + name + " at frame " + frame
                                + " channel " + channel + ": expected " + expected
                                + ", decoded " + actual);
                    }
                }
            }
            nextFrame += frames;
            int leftover = data.length - frames * FRAME_BYTES;
            carried = leftover;
            if (leftover > 0) {
                System.arraycopy(data, frames * FRAME_BYTES, carry, 0, leftover);
            }
        }

        @Override
        public void close() {
            if (codec != null) {
                try {
                    codec.stop();
                } catch (Exception ignored) {
                    // Best-effort cleanup.
                }
                try {
                    codec.release();
                } catch (Exception ignored) {
                    // Best-effort cleanup.
                }
                codec = null;
            }
            if (extractor != null) {
                try {
                    extractor.release();
                } catch (Exception ignored) {
                    // Best-effort cleanup.
                }
                extractor = null;
            }
        }
    }
}
