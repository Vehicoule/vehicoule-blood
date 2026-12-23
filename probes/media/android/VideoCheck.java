package org.vehicoule.mediacheck;

import android.graphics.ImageFormat;
import android.graphics.Rect;
import android.media.Image;
import android.media.ImageReader;
import android.media.MediaCodec;
import android.media.MediaCodecInfo;
import android.media.MediaCodecList;
import android.media.MediaExtractor;
import android.media.MediaFormat;
import android.media.MediaMuxer;
import android.os.Bundle;
import java.io.File;
import java.io.FileInputStream;
import java.io.FileOutputStream;
import java.io.IOException;
import java.io.InterruptedIOException;
import java.nio.ByteBuffer;
import java.util.ArrayList;
import java.util.HashSet;
import java.util.List;
import java.util.Set;

/** Exercises deterministic local encoding, offline decoding, seeking and pixels. */
@SuppressWarnings("deprecation")
public final class VideoCheck {
    private static final int WIDTH = 64;
    private static final int HEIGHT = 64;
    private static final int FPS = 10;
    private static final int FRAME_COUNT = 30;
    private static final long FRAME_US = 1_000_000L / FPS;
    private static final long SEEK_US = 1_000_000L;
    private static final int SEEK_FRAME = (int) (SEEK_US / FRAME_US);
    private static final int BIT_RATE = 2_000_000;

    private static final long POLL_US = 5_000L;
    private static final long CODEC_TIMEOUT_MS = 20_000L;
    private static final int MAX_CODEC_STEPS = 8_192;
    private static final int MAX_IMAGE_POLLS = 4_096;
    private static final int MAX_ENCODER_ATTEMPTS = 8;
    private static final int MAX_DECODER_ATTEMPTS = 8;
    private static final int MAX_CODEC_CANDIDATES = 32;
    private static final int MAX_CODEC_INFOS = 256;
    private static final int MAX_CAPABILITY_VALUES = 64;
    private static final int MAX_IMAGE_PLANES = 4;
    private static final int MAX_BUFFER_BYTES = 16 * 1024 * 1024;
    private static final int MAX_FILE_BYTES = 8 * 1024 * 1024;
    private static final int COPY_BUFFER_BYTES = 16 * 1024;
    private static final int MAX_COPY_STEPS = MAX_FILE_BYTES / COPY_BUFFER_BYTES + 2;

    private static final String[] MIME_TYPES = {
        "video/avc", "video/hevc", "video/mp4v-es"
    };
    private static final String CROP_LEFT = "crop-left";
    private static final String CROP_TOP = "crop-top";
    private static final String CROP_RIGHT = "crop-right";
    private static final String CROP_BOTTOM = "crop-bottom";
    private static final int[] YUV_FORMATS = {
        MediaCodecInfo.CodecCapabilities.COLOR_FormatYUV420Flexible,
        MediaCodecInfo.CodecCapabilities.COLOR_FormatYUV420Planar,
        MediaCodecInfo.CodecCapabilities.COLOR_FormatYUV420SemiPlanar,
        MediaCodecInfo.CodecCapabilities.COLOR_FormatYUV420PackedPlanar,
        MediaCodecInfo.CodecCapabilities.COLOR_FormatYUV420PackedSemiPlanar
    };

    private VideoCheck() {}

    public static void run(File dir) throws Exception {
        try {
            runChecked(dir);
        } catch (Exception error) {
            if (error instanceof IOException && error.getMessage() != null
                    && error.getMessage().startsWith("VideoCheck:")) {
                throw error;
            }
            throw new IOException("VideoCheck: " + error, error);
        }
    }

    private static void runChecked(File dir) throws Exception {
        if (dir == null) throw failure("caller directory is null");
        if (!dir.isDirectory()) throw failure("caller directory is not a directory: " + dir);
        File[] entries = dir.listFiles();
        if (entries == null) throw failure("cannot list caller directory: " + dir);
        if (entries.length != 0) throw failure("caller directory is not empty: " + dir);

        File original = new File(dir, "original.mp4");
        File offline = new File(dir, "offline.mp4");
        Fixture fixture = encode(original);
        Check.checkpoint(dir, 2, (int) (SEEK_US / 1000));
        copyFile(original, offline);
        if (!original.delete() || original.exists()) {
            throw failure("could not delete original " + original);
        }
        long restoredUs = Check.resume(dir, 2) * 1000L;
        if (restoredUs != SEEK_US) throw failure("wrong restored timestamp " + restoredUs);

        decodeOffline(offline, fixture.mime, 0);
        decodeOffline(offline, fixture.mime, restoredUs);
        System.out.println("PASS VideoCheck " + fixture.encoderName + " " + fixture.mime
                + ": " + FRAME_COUNT + " frames, offline copy, seek " + (SEEK_US / 1000) + " ms");
    }

    private static Fixture encode(File output) throws Exception {
        List<EncoderCandidate> candidates = encoderCandidates();
        if (candidates.isEmpty()) {
            throw failure("no byte-buffer YUV420 encoder is advertised for " + String.join(", ", MIME_TYPES));
        }
        StringBuilder failures = new StringBuilder();
        int attempts = 0;
        for (EncoderCandidate candidate : candidates) {
            if (attempts >= MAX_ENCODER_ATTEMPTS) break;
            attempts++;
            deleteIfExists(output);
            try {
                encodeOnce(output, candidate);
                return new Fixture(candidate.mime, candidate.name);
            } catch (Exception error) {
                if (error instanceof InterruptedIOException) throw error;
                appendFailure(failures, encoderLabel(candidate), error);
                try {
                    deleteIfExists(output);
                } catch (Exception cleanup) {
                    appendFailure(failures, "encoder cleanup", cleanup);
                }
            }
        }
        throw failure("unable to generate a deterministic video; " + failures);
    }

    private static void encodeOnce(File output, EncoderCandidate candidate) throws Exception {
        MediaCodec encoder = null;
        MediaMuxer muxer = null;
        boolean encoderStarted = false;
        boolean muxerStarted = false;
        try {
            encoder = MediaCodec.createByCodecName(candidate.name);
            MediaFormat format = MediaFormat.createVideoFormat(candidate.mime, WIDTH, HEIGHT);
            format.setInteger(MediaFormat.KEY_COLOR_FORMAT, candidate.colorFormat);
            format.setInteger(MediaFormat.KEY_BIT_RATE, BIT_RATE);
            format.setInteger(MediaFormat.KEY_FRAME_RATE, FPS);
            format.setFloat(MediaFormat.KEY_I_FRAME_INTERVAL, 1.0f);
            if (candidate.profile >= 0) {
                format.setInteger(MediaFormat.KEY_PROFILE, candidate.profile);
            }
            encoder.configure(format, null, null, MediaCodec.CONFIGURE_FLAG_ENCODE);
            encoder.start();
            encoderStarted = true;
            MediaFormat inputFormat = encoder.getInputFormat();
            muxer = new MediaMuxer(output.getAbsolutePath(), MediaMuxer.OutputFormat.MUXER_OUTPUT_MPEG_4);

            int track = -1;
            int nextFrame = 0;
            int encodedFrames = 0;
            boolean inputEos = false;
            boolean outputEos = false;
            boolean[] encoded = new boolean[FRAME_COUNT];
            long deadline = newDeadline();
            for (int step = 0; step < MAX_CODEC_STEPS && !outputEos; step++) {
                checkDeadline(deadline, "encoder " + candidate.name);
                if (!inputEos) {
                    int inputIndex = encoder.dequeueInputBuffer(POLL_US);
                    if (inputIndex >= 0) {
                        if (nextFrame >= FRAME_COUNT) {
                            encoder.queueInputBuffer(inputIndex, 0, 0, 0,
                                    MediaCodec.BUFFER_FLAG_END_OF_STREAM);
                            inputEos = true;
                        } else {
                            if (nextFrame == SEEK_FRAME) requestSyncFrame(encoder);
                            int size = fillEncoderInput(encoder, inputIndex, nextFrame,
                                    candidate, inputFormat);
                            encoder.queueInputBuffer(inputIndex, 0, size,
                                    nextFrame * FRAME_US, 0);
                            nextFrame++;
                        }
                    } else if (inputIndex != MediaCodec.INFO_TRY_AGAIN_LATER) {
                        throw failure("encoder dequeueInputBuffer returned " + inputIndex);
                    }
                }

                MediaCodec.BufferInfo info = new MediaCodec.BufferInfo();
                int outputIndex = encoder.dequeueOutputBuffer(info, POLL_US);
                if (outputIndex == MediaCodec.INFO_OUTPUT_FORMAT_CHANGED) {
                    if (track >= 0) throw failure("encoder changed format twice");
                    MediaFormat outputFormat = encoder.getOutputFormat();
                    String mime = outputFormat.getString(MediaFormat.KEY_MIME);
                    if (!candidate.mime.equals(mime)) {
                        throw failure("encoder output MIME " + mime + " expected " + candidate.mime);
                    }
                    track = muxer.addTrack(outputFormat);
                    muxer.start();
                    muxerStarted = true;
                    continue;
                }
                if (outputIndex == MediaCodec.INFO_TRY_AGAIN_LATER
                        || outputIndex == MediaCodec.INFO_OUTPUT_BUFFERS_CHANGED) {
                    continue;
                }
                if (outputIndex < 0) {
                    throw failure("encoder dequeueOutputBuffer returned " + outputIndex);
                }

                boolean eos = (info.flags & MediaCodec.BUFFER_FLAG_END_OF_STREAM) != 0;
                try {
                    if ((info.flags & MediaCodec.BUFFER_FLAG_CODEC_CONFIG) == 0 && info.size > 0) {
                        if (track < 0 || !muxerStarted) {
                            throw failure("encoder produced data before muxer startup");
                        }
                        int frame = frameIndex(info.presentationTimeUs);
                        if (frame < 0) {
                            throw failure("encoder timestamp " + info.presentationTimeUs + " is not on the fixture grid");
                        }
                        if (encoded[frame]) {
                            throw failure("encoder produced duplicate timestamp " + info.presentationTimeUs);
                        }
                        ByteBuffer buffer = encoder.getOutputBuffer(outputIndex);
                        if (buffer == null) throw failure("encoder output buffer is null");
                        if (buffer.capacity() <= 0 || buffer.capacity() > MAX_BUFFER_BYTES) {
                            throw failure("encoder output buffer has invalid capacity");
                        }
                        long end = (long) info.offset + info.size;
                        if (info.offset < 0 || info.size < 0 || end > buffer.capacity()) {
                            throw failure("encoder output bounds are invalid");
                        }
                        ByteBuffer sample = buffer.duplicate();
                        sample.clear();
                        sample.position(info.offset);
                        sample.limit((int) end);
                        muxer.writeSampleData(track, sample, info);
                        encoded[frame] = true;
                        encodedFrames++;
                    }
                } finally {
                    encoder.releaseOutputBuffer(outputIndex, false);
                }
                if (eos) outputEos = true;
            }
            if (!outputEos) throw failure("encoder did not reach EOS within its bounds");
            if (nextFrame != FRAME_COUNT) {
                throw failure("encoder accepted " + nextFrame + " of " + FRAME_COUNT + " frames");
            }
            if (encodedFrames != FRAME_COUNT) {
                throw failure("encoder produced " + encodedFrames + " of " + FRAME_COUNT + " frames");
            }
            for (int frame = 0; frame < FRAME_COUNT; frame++) {
                if (!encoded[frame]) throw failure("encoder omitted frame " + frame);
            }
            if (track < 0 || !muxerStarted) throw failure("encoder never supplied a muxer track");
            muxer.stop();
            muxerStarted = false;
            encoder.stop();
            encoderStarted = false;
        } finally {
            if (encoderStarted && encoder != null) {
                try { encoder.stop(); } catch (RuntimeException ignored) {}
            }
            if (encoder != null) {
                try { encoder.release(); } catch (RuntimeException ignored) {}
            }
            if (muxerStarted && muxer != null) {
                try { muxer.stop(); } catch (RuntimeException ignored) {}
            }
            if (muxer != null) {
                try { muxer.release(); } catch (RuntimeException ignored) {}
            }
        }
    }

    private static int fillEncoderInput(MediaCodec encoder, int index, int frame,
            EncoderCandidate candidate, MediaFormat inputFormat) throws IOException {
        if (candidate.colorFormat == MediaCodecInfo.CodecCapabilities.COLOR_FormatYUV420Flexible) {
            Image image = null;
            try {
                image = encoder.getInputImage(index);
                if (image == null) throw failure("flexible encoder returned no input Image");
                fillImage(image, frame);
            } catch (IOException error) {
                throw error;
            } catch (RuntimeException error) {
                throw failure("cannot fill flexible encoder input", error);
            } finally {
                if (image != null) {
                    try { image.close(); } catch (RuntimeException ignored) {}
                }
            }
            return WIDTH * HEIGHT * 3 / 2;
        }

        ByteBuffer buffer = encoder.getInputBuffer(index);
        if (buffer == null) throw failure("byte-buffer encoder returned no input buffer");
        buffer.clear();
        return fillDirectBuffer(buffer, frame, inputFormat);
    }

    private static int fillDirectBuffer(ByteBuffer buffer, int frame, MediaFormat format)
            throws IOException {
        if (format == null) throw failure("encoder input format is null");
        int stride = intValue(format, MediaFormat.KEY_STRIDE, WIDTH);
        int sliceHeight = intValue(format, MediaFormat.KEY_SLICE_HEIGHT, HEIGHT);
        if (stride < WIDTH || sliceHeight < HEIGHT) {
            throw failure("encoder stride " + stride + "x" + sliceHeight + " is too small");
        }
        long frameSize = (long) stride * sliceHeight * 3 / 2;
        if (frameSize <= 0 || frameSize > buffer.capacity() || frameSize > MAX_BUFFER_BYTES
                || buffer.capacity() > MAX_BUFFER_BYTES) {
            throw failure("encoder frame size " + frameSize + " exceeds buffer " + buffer.capacity());
        }
        fillBytes(buffer, 128);
        for (int y = 0; y < HEIGHT; y++) {
            for (int x = 0; x < WIDTH; x++) {
                putByte(buffer, (long) y * stride + x, expectedLuma(frame, x, y));
            }
        }
        return (int) frameSize;
    }

    private static void fillImage(Image image, int frame) throws IOException {
        Rect crop = image.getCropRect();
        int left = crop != null ? crop.left : 0;
        int top = crop != null ? crop.top : 0;
        int width = crop != null ? crop.width() : image.getWidth();
        int height = crop != null ? crop.height() : image.getHeight();
        if (left < 0 || top < 0 || width != WIDTH || height != HEIGHT) {
            throw failure("encoder Image crop is " + width + "x" + height + " at "
                    + left + "," + top + ", expected " + WIDTH + "x" + HEIGHT);
        }
        Image.Plane[] planes = image.getPlanes();
        if (planes == null || planes.length < 3 || planes.length > MAX_IMAGE_PLANES) {
            throw failure("encoder Image has an unsupported YUV plane count");
        }
        for (int plane = 0; plane < planes.length; plane++) {
            fillBytes(planeBuffer(planes[plane]), 128);
        }
        Image.Plane yPlane = planes[0];
        ByteBuffer yBuffer = planeBuffer(yPlane);
        int rowStride = yPlane.getRowStride();
        int pixelStride = yPlane.getPixelStride();
        if (rowStride <= 0 || pixelStride <= 0) {
            throw failure("encoder Y plane has invalid strides");
        }
        for (int y = 0; y < HEIGHT; y++) {
            for (int x = 0; x < WIDTH; x++) {
                long offset = (long) (top + y) * rowStride
                        + (long) (left + x) * pixelStride;
                putByte(yBuffer, offset, expectedLuma(frame, x, y));
            }
        }
    }

    private static void requestSyncFrame(MediaCodec encoder) {
        Bundle parameters = new Bundle();
        parameters.putInt(MediaCodec.PARAMETER_KEY_REQUEST_SYNC_FRAME, 0);
        try {
            encoder.setParameters(parameters);
        } catch (RuntimeException ignored) {
            // Previous-sync seeking still decodes forward when this optional request is unavailable.
        }
    }

    private static void decodeOffline(File file, String mime, long seekUs) throws Exception {
        boolean seek = seekUs > 0;
        List<DecoderCandidate> candidates = decoderCandidates(mime);
        if (candidates.isEmpty()) {
            throw failure("no decoder is advertised for " + mime);
        }
        StringBuilder failures = new StringBuilder();
        int attempts = 0;
        for (DecoderCandidate candidate : candidates) {
            if (attempts >= MAX_DECODER_ATTEMPTS) break;
            attempts++;
            try {
                decodeOnce(file, mime, candidate, seekUs);
                return;
            } catch (Exception error) {
                if (error instanceof InterruptedIOException) throw error;
                appendFailure(failures, decoderLabel(candidate) + (seek ? " seek" : " full"), error);
            }
        }
        throw failure((seek ? "seek" : "full") + " decode of offline copy failed; " + failures);
    }

    private static void decodeOnce(File file, String mime, DecoderCandidate candidate, long seekUs)
            throws Exception {
        boolean seek = seekUs > 0;
        MediaExtractor extractor = new MediaExtractor();
        MediaCodec decoder = null;
        ImageReader reader = null;
        boolean decoderStarted = false;
        try {
            extractor.setDataSource(file.getAbsolutePath());
            int track = findVideoTrack(extractor, mime);
            MediaFormat format = extractor.getTrackFormat(track);
            extractor.selectTrack(track);
            if (seek) {
                extractor.seekTo(seekUs, MediaExtractor.SEEK_TO_PREVIOUS_SYNC);
                long sampleTime = extractor.getSampleTime();
                if (sampleTime < 0 || sampleTime > SEEK_US) {
                    throw failure("seek sample timestamp " + sampleTime + " is after " + SEEK_US);
                }
            }

            decoder = MediaCodec.createByCodecName(candidate.name);
            if (candidate.surface) {
                reader = ImageReader.newInstance(WIDTH, HEIGHT, ImageFormat.YUV_420_888, 4);
                format.setInteger(MediaFormat.KEY_COLOR_FORMAT,
                        MediaCodecInfo.CodecCapabilities.COLOR_FormatSurface);
                decoder.configure(format, reader.getSurface(), null, 0);
            } else {
                format.setInteger(MediaFormat.KEY_COLOR_FORMAT, candidate.colorFormat);
                decoder.configure(format, null, null, 0);
            }
            decoder.start();
            decoderStarted = true;

            DecodeState state = new DecodeState();
            MediaFormat outputFormat = format;
            boolean inputEos = false;
            boolean outputEos = false;
            boolean extractorDone = false;
            int extractedSamples = 0;
            long deadline = newDeadline();
            for (int step = 0; step < MAX_CODEC_STEPS && !outputEos; step++) {
                checkDeadline(deadline, "decoder " + candidate.name);
                if (!inputEos) {
                    int inputIndex = decoder.dequeueInputBuffer(POLL_US);
                    if (inputIndex >= 0) {
                        if (extractorDone) {
                            decoder.queueInputBuffer(inputIndex, 0, 0, 0,
                                    MediaCodec.BUFFER_FLAG_END_OF_STREAM);
                            inputEos = true;
                        } else {
                            ByteBuffer input = decoder.getInputBuffer(inputIndex);
                            if (input == null) throw failure("decoder input buffer is null");
                            if (input.capacity() <= 0 || input.capacity() > MAX_BUFFER_BYTES) {
                                throw failure("decoder input buffer has invalid capacity");
                            }
                            input.clear();
                            int size = extractor.readSampleData(input, 0);
                            if (size < 0) {
                                decoder.queueInputBuffer(inputIndex, 0, 0, 0,
                                        MediaCodec.BUFFER_FLAG_END_OF_STREAM);
                                inputEos = true;
                            } else {
                                long sampleTime = extractor.getSampleTime();
                                if (size == 0 || size > input.capacity() || frameIndex(sampleTime) < 0) {
                                    throw failure("invalid extractor sample size/timestamp " + size
                                            + "/" + sampleTime);
                                }
                                decoder.queueInputBuffer(inputIndex, 0, size, sampleTime, 0);
                                extractedSamples++;
                                if (extractedSamples > FRAME_COUNT) {
                                    throw failure("extractor returned too many samples");
                                }
                                if (!extractor.advance()) extractorDone = true;
                            }
                        }
                    } else if (inputIndex != MediaCodec.INFO_TRY_AGAIN_LATER) {
                        throw failure("decoder dequeueInputBuffer returned " + inputIndex);
                    }
                }

                MediaCodec.BufferInfo info = new MediaCodec.BufferInfo();
                int outputIndex = decoder.dequeueOutputBuffer(info, POLL_US);
                if (outputIndex == MediaCodec.INFO_OUTPUT_FORMAT_CHANGED) {
                    outputFormat = decoder.getOutputFormat();
                    continue;
                }
                if (outputIndex == MediaCodec.INFO_TRY_AGAIN_LATER
                        || outputIndex == MediaCodec.INFO_OUTPUT_BUFFERS_CHANGED) {
                    continue;
                }
                if (outputIndex < 0) {
                    throw failure("decoder dequeueOutputBuffer returned " + outputIndex);
                }

                boolean eos = (info.flags & MediaCodec.BUFFER_FLAG_END_OF_STREAM) != 0;
                boolean config = (info.flags & MediaCodec.BUFFER_FLAG_CODEC_CONFIG) != 0;
                boolean released = false;
                try {
                    if (!config && !(eos && info.size == 0)
                            && (candidate.surface || info.size > 0)) {
                        if ((info.flags & MediaCodec.BUFFER_FLAG_PARTIAL_FRAME) != 0) {
                            throw failure("decoder returned a partial frame");
                        }
                        int frame = frameIndex(info.presentationTimeUs);
                        if (frame < 0) {
                            throw failure("decoder timestamp " + info.presentationTimeUs
                                    + " is not on the fixture grid");
                        }
                        if (state.seen[frame]) {
                            throw failure("decoder produced duplicate frame " + frame);
                        }
                        if (state.previousPts != Long.MIN_VALUE
                                && info.presentationTimeUs <= state.previousPts) {
                            throw failure("decoder timestamps are not strictly increasing");
                        }
                        if (candidate.surface) {
                            decoder.releaseOutputBuffer(outputIndex, true);
                            released = true;
                            Image image = acquireImage(reader, deadline);
                            try {
                                verifyImage(image, frame, "surface decode");
                            } finally {
                                image.close();
                            }
                        } else {
                            Image image = null;
                            try {
                                image = decoder.getOutputImage(outputIndex);
                                if (image != null) {
                                    verifyImage(image, frame, "buffer decode");
                                } else {
                                    verifyBuffer(decoder, outputIndex, info, outputFormat,
                                            candidate.colorFormat, frame);
                                }
                            } finally {
                                if (image != null) image.close();
                            }
                        }
                        state.seen[frame] = true;
                        state.frames++;
                        state.previousPts = info.presentationTimeUs;
                    }
                } finally {
                    if (!released) decoder.releaseOutputBuffer(outputIndex, false);
                }
                if (eos) outputEos = true;
            }
            if (!outputEos) throw failure("decoder did not reach EOS within its bounds");
            int firstRequired = seek ? SEEK_FRAME : 0;
            for (int frame = firstRequired; frame < FRAME_COUNT; frame++) {
                if (!state.seen[frame]) {
                    throw failure((seek ? "seek" : "full") + " decode omitted frame " + frame);
                }
            }
            if (!seek && state.frames != FRAME_COUNT) {
                throw failure("full decode returned " + state.frames + " frames");
            }
        } finally {
            if (decoderStarted && decoder != null) {
                try { decoder.stop(); } catch (RuntimeException ignored) {}
            }
            if (decoder != null) {
                try { decoder.release(); } catch (RuntimeException ignored) {}
            }
            if (reader != null) {
                try { reader.close(); } catch (RuntimeException ignored) {}
            }
            try { extractor.release(); } catch (RuntimeException ignored) {}
        }
    }

    private static int findVideoTrack(MediaExtractor extractor, String mime) throws IOException {
        int count = extractor.getTrackCount();
        if (count <= 0 || count > 16) throw failure("unexpected extractor track count " + count);
        for (int track = 0; track < count; track++) {
            MediaFormat format = extractor.getTrackFormat(track);
            String type = format.getString(MediaFormat.KEY_MIME);
            if (!mime.equals(type)) continue;
            int width = intValue(format, MediaFormat.KEY_WIDTH, -1);
            int height = intValue(format, MediaFormat.KEY_HEIGHT, -1);
            if (width != WIDTH || height != HEIGHT) {
                throw failure("video track dimensions " + width + "x" + height
                        + " expected " + WIDTH + "x" + HEIGHT);
            }
            return track;
        }
        throw failure("offline copy has no " + mime + " track");
    }

    private static void verifyImage(Image image, int frame, String stage) throws IOException {
        if (image == null) throw failure(stage + " returned no Image for frame " + frame);
        Rect crop = image.getCropRect();
        int left = crop != null ? crop.left : 0;
        int top = crop != null ? crop.top : 0;
        int width = crop != null ? crop.width() : image.getWidth();
        int height = crop != null ? crop.height() : image.getHeight();
        if (left < 0 || top < 0 || width != WIDTH || height != HEIGHT
                || left + width > image.getWidth() || top + height > image.getHeight()) {
            throw failure(stage + " Image crop is invalid for frame " + frame);
        }
        Image.Plane[] planes = image.getPlanes();
        if (planes == null || planes.length < 3 || planes.length > MAX_IMAGE_PLANES) {
            throw failure(stage + " Image has an unsupported YUV plane count for frame " + frame);
        }
        Image.Plane plane = planes[0];
        ByteBuffer buffer = planeBuffer(plane);
        int rowStride = plane.getRowStride();
        int pixelStride = plane.getPixelStride();
        verifyContent(new LumaReader() {
            @Override public int read(int x, int y) throws IOException {
                return readPlane(buffer, rowStride, pixelStride, left + x, top + y, 0);
            }
        }, frame, stage);
    }

    private static void verifyBuffer(MediaCodec decoder, int index, MediaCodec.BufferInfo info,
            MediaFormat format, int requestedColor, int frame) throws IOException {
        int actualColor = intValue(format, MediaFormat.KEY_COLOR_FORMAT, requestedColor);
        if (actualColor == MediaCodecInfo.CodecCapabilities.COLOR_FormatYUV420Flexible) {
            throw failure("flexible decoder returned no output Image for frame " + frame);
        }
        ByteBuffer buffer = decoder.getOutputBuffer(index);
        if (buffer == null) throw failure("decoder output buffer is null for frame " + frame);
        if (buffer.capacity() <= 0 || buffer.capacity() > MAX_BUFFER_BYTES) {
            throw failure("decoder output buffer has invalid capacity for frame " + frame);
        }
        long end = (long) info.offset + info.size;
        if (info.offset < 0 || info.size <= 0 || end > buffer.capacity()) {
            throw failure("decoder output bounds are invalid for frame " + frame);
        }
        ByteBuffer sample = buffer.duplicate();
        sample.clear();
        sample.limit((int) end);
        int stride = intValue(format, MediaFormat.KEY_STRIDE, WIDTH);
        int sliceHeight = intValue(format, MediaFormat.KEY_SLICE_HEIGHT, HEIGHT);
        Crop crop = cropFromFormat(format);
        if (stride < crop.left + WIDTH || sliceHeight < crop.top + HEIGHT) {
            throw failure("decoder stride/crop is invalid for frame " + frame);
        }
        verifyContent(new LumaReader() {
            @Override public int read(int x, int y) throws IOException {
                return readPlane(sample, stride, 1, crop.left + x, crop.top + y, info.offset);
            }
        }, frame, "buffer decode");
    }

    private static Crop cropFromFormat(MediaFormat format) throws IOException {
        int left = intValue(format, CROP_LEFT, 0);
        int top = intValue(format, CROP_TOP, 0);
        int right = intValue(format, CROP_RIGHT, left + WIDTH - 1);
        int bottom = intValue(format, CROP_BOTTOM, top + HEIGHT - 1);
        int width = right - left + 1;
        int height = bottom - top + 1;
        // MediaCodec formats commonly use inclusive crop bounds; some use exclusive bounds.
        if (width == WIDTH + 1 && right == left + WIDTH) width = WIDTH;
        if (height == HEIGHT + 1 && bottom == top + HEIGHT) height = HEIGHT;
        if (left < 0 || top < 0 || width != WIDTH || height != HEIGHT) {
            throw failure("decoder crop " + left + "," + top + " " + width + "x" + height
                    + " expected " + WIDTH + "x" + HEIGHT);
        }
        return new Crop(left, top);
    }

    private static void verifyContent(LumaReader reader, int frame, String stage) throws IOException {
        for (int band = 0; band < 2; band++) {
            int centerY = band == 0 ? HEIGHT / 4 : 3 * HEIGHT / 4;
            for (int stripe = 0; stripe < 8; stripe++) {
                int centerX = stripe * (WIDTH / 8) + WIDTH / 16;
                int sum = 0;
                for (int dy = -1; dy <= 1; dy++) {
                    for (int dx = -1; dx <= 1; dx++) {
                        sum += reader.read(centerX + dx, centerY + dy);
                    }
                }
                int actual = sum / 9;
                boolean expectedHigh = expectedHigh(frame, stripe, band);
                if ((expectedHigh && actual < 160) || (!expectedHigh && actual > 96)) {
                    throw failure(stage + " content mismatch at frame " + frame + ", stripe "
                            + stripe + ", band " + band + ": luma " + actual
                            + " expected " + (expectedHigh ? "high" : "low"));
                }
            }
        }
    }

    private static int readPlane(ByteBuffer buffer, int rowStride, int pixelStride,
            int x, int y, long base) throws IOException {
        if (rowStride <= 0 || pixelStride <= 0 || x < 0 || y < 0) {
            throw failure("invalid YUV plane read coordinates");
        }
        long offset = base + (long) y * rowStride + (long) x * pixelStride;
        if (offset < base || offset >= buffer.limit()) {
            throw failure("YUV plane read is outside the buffer");
        }
        return buffer.get((int) offset) & 0xff;
    }

    private static int expectedLuma(int frame, int x, int y) {
        int stripe = x * 8 / WIDTH;
        int band = y >= HEIGHT / 2 ? 1 : 0;
        return expectedHigh(frame, stripe, band) ? 224 : 32;
    }

    private static boolean expectedHigh(int frame, int stripe, int band) {
        int code = frame ^ 0x5a;
        return (((code >>> stripe) & 1) ^ band) != 0;
    }

    private static Image acquireImage(ImageReader reader, long deadline) throws IOException {
        for (int poll = 0; poll < MAX_IMAGE_POLLS; poll++) {
            Image image = reader.acquireNextImage();
            if (image != null) return image;
            checkDeadline(deadline, "ImageReader");
            pause(deadline, "ImageReader");
        }
        throw failure("ImageReader did not provide a frame within its poll bound");
    }

    private static List<EncoderCandidate> encoderCandidates() throws IOException {
        MediaCodecInfo[] infos = codecInfos();
        ArrayList<EncoderCandidate> result = new ArrayList<>();
        Set<String> seen = new HashSet<>();
        for (String mime : MIME_TYPES) {
            for (int infoIndex = 0; infoIndex < infos.length && infoIndex < MAX_CODEC_INFOS; infoIndex++) {
                MediaCodecInfo info = infos[infoIndex];
                if (result.size() >= MAX_CODEC_CANDIDATES) return result;
                if (!info.isEncoder()) continue;
                MediaCodecInfo.CodecCapabilities capabilities = capabilities(info, mime);
                if (capabilities == null) continue;
                int profile = baselineProfile(mime, capabilities);
                for (int colorFormat : YUV_FORMATS) {
                    if (!supports(capabilities.colorFormats, colorFormat)) continue;
                    String key = info.getName() + "/" + mime + "/" + colorFormat;
                    if (seen.add(key)) {
                        result.add(new EncoderCandidate(mime, info.getName(), colorFormat, profile));
                    }
                    if (result.size() >= MAX_CODEC_CANDIDATES) return result;
                }
            }
        }
        return result;
    }

    private static List<DecoderCandidate> decoderCandidates(String mime) throws IOException {
        MediaCodecInfo[] infos = codecInfos();
        ArrayList<DecoderCandidate> result = new ArrayList<>();
        Set<String> seen = new HashSet<>();
        for (int infoIndex = 0; infoIndex < infos.length && infoIndex < MAX_CODEC_INFOS; infoIndex++) {
            MediaCodecInfo info = infos[infoIndex];
            if (result.size() >= MAX_CODEC_CANDIDATES) break;
            if (info.isEncoder()) continue;
            MediaCodecInfo.CodecCapabilities capabilities = capabilities(info, mime);
            if (capabilities == null) continue;
            boolean yuv = false;
            for (int colorFormat : YUV_FORMATS) {
                if (!supports(capabilities.colorFormats, colorFormat)) continue;
                yuv = true;
                String key = info.getName() + "/" + colorFormat;
                if (seen.add(key)) {
                    result.add(new DecoderCandidate(info.getName(), colorFormat, false));
                }
                if (result.size() >= MAX_CODEC_CANDIDATES) break;
            }
            if (result.size() >= MAX_CODEC_CANDIDATES) break;
            if (!yuv || supports(capabilities.colorFormats,
                    MediaCodecInfo.CodecCapabilities.COLOR_FormatSurface)) {
                String key = info.getName() + "/surface";
                if (seen.add(key)) result.add(new DecoderCandidate(info.getName(), 0, true));
            }
        }
        return result;
    }

    private static MediaCodecInfo[] codecInfos() throws IOException {
        try {
            return new MediaCodecList(MediaCodecList.ALL_CODECS).getCodecInfos();
        } catch (RuntimeException error) {
            throw failure("cannot enumerate MediaCodec codecs", error);
        }
    }

    private static MediaCodecInfo.CodecCapabilities capabilities(MediaCodecInfo info, String mime) {
        try {
            return info.getCapabilitiesForType(mime);
        } catch (RuntimeException error) {
            return null;
        }
    }

    private static int baselineProfile(String mime,
            MediaCodecInfo.CodecCapabilities capabilities) {
        if (!"video/avc".equals(mime) || capabilities.profileLevels == null) return -1;
        int count = Math.min(capabilities.profileLevels.length, MAX_CAPABILITY_VALUES);
        for (int index = 0; index < count; index++) {
            MediaCodecInfo.CodecProfileLevel level = capabilities.profileLevels[index];
            if (level != null && level.profile
                    == MediaCodecInfo.CodecProfileLevel.AVCProfileBaseline) {
                return level.profile;
            }
        }
        return -1;
    }

    private static boolean supports(int[] formats, int wanted) {
        if (formats == null) return false;
        int count = Math.min(formats.length, MAX_CAPABILITY_VALUES);
        for (int index = 0; index < count; index++) {
            if (formats[index] == wanted) return true;
        }
        return false;
    }

    private static int intValue(MediaFormat format, String key, int fallback) {
        return format.containsKey(key) ? format.getInteger(key) : fallback;
    }

    private static void copyFile(File source, File target) throws IOException {
        long length = source.length();
        if (length <= 0 || length > MAX_FILE_BYTES) {
            throw failure("generated video has invalid size " + length);
        }
        if (target.exists()) throw failure("offline target already exists " + target);
        try (FileInputStream input = new FileInputStream(source);
                FileOutputStream output = new FileOutputStream(target)) {
            byte[] buffer = new byte[COPY_BUFFER_BYTES];
            long remaining = length;
            for (int step = 0; remaining > 0; step++) {
                if (step >= MAX_COPY_STEPS) throw failure("file copy exceeded its bound");
                int wanted = (int) Math.min((long) buffer.length, remaining);
                int count = input.read(buffer, 0, wanted);
                if (count < 0) throw failure("generated video ended during copy");
                if (count == 0) continue;
                output.write(buffer, 0, count);
                remaining -= count;
            }
            if (input.read() != -1) throw failure("generated video grew during copy");
            output.getFD().sync();
        }
        if (target.length() != length) throw failure("offline copy length differs from original");
    }

    private static void deleteIfExists(File file) throws IOException {
        if (file.exists() && !file.delete()) throw failure("cannot remove generated file " + file);
    }

    private static int frameIndex(long presentationTimeUs) {
        if (presentationTimeUs < 0 || presentationTimeUs % FRAME_US != 0) return -1;
        long frame = presentationTimeUs / FRAME_US;
        return frame >= 0 && frame < FRAME_COUNT ? (int) frame : -1;
    }

    private static ByteBuffer planeBuffer(Image.Plane plane) throws IOException {
        ByteBuffer buffer = plane.getBuffer();
        if (buffer == null) throw failure("YUV plane buffer is null");
        ByteBuffer copy = buffer.duplicate();
        copy.clear();
        if (copy.capacity() <= 0 || copy.capacity() > MAX_BUFFER_BYTES) {
            throw failure("YUV plane buffer has invalid capacity " + copy.capacity());
        }
        return copy;
    }

    private static void fillBytes(ByteBuffer buffer, int value) throws IOException {
        if (buffer.capacity() <= 0 || buffer.capacity() > MAX_BUFFER_BYTES) {
            throw failure("YUV buffer has invalid capacity " + buffer.capacity());
        }
        for (int index = 0; index < buffer.capacity(); index++) {
            buffer.put(index, (byte) value);
        }
    }

    private static void putByte(ByteBuffer buffer, long offset, int value) throws IOException {
        if (offset < 0 || offset >= buffer.limit()) {
            throw failure("YUV plane write is outside the buffer");
        }
        buffer.put((int) offset, (byte) value);
    }

    private static long newDeadline() {
        return System.nanoTime() + CODEC_TIMEOUT_MS * 1_000_000L;
    }

    private static void checkDeadline(long deadline, String stage) throws IOException {
        if (System.nanoTime() - deadline >= 0) {
            throw failure(stage + " exceeded " + CODEC_TIMEOUT_MS + " ms");
        }
    }

    private static void pause(long deadline, String stage) throws IOException {
        checkDeadline(deadline, stage);
        try {
            Thread.sleep(1L);
        } catch (InterruptedException error) {
            Thread.currentThread().interrupt();
            InterruptedIOException interrupted = new InterruptedIOException(
                    "VideoCheck: interrupted during " + stage);
            interrupted.initCause(error);
            throw interrupted;
        }
    }

    private static String encoderLabel(EncoderCandidate candidate) {
        return candidate.name + "/" + candidate.mime + "/0x"
                + Integer.toHexString(candidate.colorFormat);
    }

    private static String decoderLabel(DecoderCandidate candidate) {
        return candidate.name + (candidate.surface ? "/surface" : "/0x"
                + Integer.toHexString(candidate.colorFormat));
    }

    private static void appendFailure(StringBuilder failures, String label, Throwable error) {
        if (failures.length() >= 4_000) return;
        String detail = error.toString();
        if (detail.length() > 360) detail = detail.substring(0, 360);
        failures.append("; ").append(label).append(": ").append(detail);
    }

    private static IOException failure(String message) {
        return new IOException("VideoCheck: " + message);
    }

    private static IOException failure(String message, Throwable cause) {
        return new IOException("VideoCheck: " + message, cause);
    }

    private interface LumaReader {
        int read(int x, int y) throws IOException;
    }

    private static final class Fixture {
        final String mime;
        final String encoderName;

        Fixture(String mime, String encoderName) {
            this.mime = mime;
            this.encoderName = encoderName;
        }
    }

    private static final class EncoderCandidate {
        final String mime;
        final String name;
        final int colorFormat;
        final int profile;

        EncoderCandidate(String mime, String name, int colorFormat, int profile) {
            this.mime = mime;
            this.name = name;
            this.colorFormat = colorFormat;
            this.profile = profile;
        }
    }

    private static final class DecoderCandidate {
        final String name;
        final int colorFormat;
        final boolean surface;

        DecoderCandidate(String name, int colorFormat, boolean surface) {
            this.name = name;
            this.colorFormat = colorFormat;
            this.surface = surface;
        }
    }

    private static final class Crop {
        final int left;
        final int top;

        Crop(int left, int top) {
            this.left = left;
            this.top = top;
        }
    }

    private static final class DecodeState {
        final boolean[] seen = new boolean[FRAME_COUNT];
        int frames;
        long previousPts = Long.MIN_VALUE;
    }
}
