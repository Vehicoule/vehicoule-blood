package org.vehicoule.mediacheck;

import android.media.MediaCodec;
import android.media.MediaCodecInfo;
import android.media.MediaCodecList;
import android.media.MediaExtractor;
import android.media.MediaFormat;
import android.media.MediaMuxer;
import java.io.File;
import java.io.IOException;
import java.io.InterruptedIOException;
import java.nio.ByteBuffer;
import java.nio.ByteOrder;
import java.nio.charset.StandardCharsets;
import java.util.ArrayList;
import java.util.Arrays;
import java.util.HashSet;
import java.util.List;
import java.util.Set;

/**
 * Builds a real local MP4 with MediaMuxer holding one AVC video track and two
 * distinct AAC audio tracks (44100 Hz mono 64 kbps, languages "eng" and "fra"),
 * proves real multi-track demuxing by reading encoded packets from every track
 * with MediaExtractor, then drives Blood's video track model over JNI with the
 * discovered audio track IDs: audio/subtitle switching must never move the
 * playhead, stale loads are rejected after switching to an alternate cut, and
 * both cuts resume at their own persisted positions after a SQLite v5 restore.
 * All codec loops are bounded by deadlines and step caps so they never hang.
 */
@SuppressWarnings("deprecation")
public final class VideoTracksCheck {
    private static final int WIDTH = 64;
    private static final int HEIGHT = 64;
    private static final int FPS = 10;
    private static final int FRAME_COUNT = 10;
    private static final long FRAME_US = 1_000_000L / FPS;
    private static final int VIDEO_BIT_RATE = 2_000_000;

    private static final String VIDEO_MIME = "video/avc";
    private static final String AUDIO_MIME = "audio/mp4a-latm";
    private static final int RATE = 44100;
    private static final int CHANNELS = 1;
    private static final int AUDIO_BIT_RATE = 64_000;
    private static final int PCM_BUFFERS = 5;
    private static final int PCM_FRAMES_PER_BUFFER = 1024;
    private static final String[] LANGUAGES = { "eng", "fra" };

    private static final long SUBTITLE_FIRST = 1L;
    private static final long SUBTITLE_SECOND = 2L;

    private static final long POLL_US = 5_000L;
    private static final long CODEC_TIMEOUT_MS = 20_000L;
    private static final int MAX_CODEC_STEPS = 8_192;
    private static final int MAX_ENCODER_ATTEMPTS = 8;
    private static final int MAX_CODEC_CANDIDATES = 32;
    private static final int MAX_CODEC_INFOS = 256;
    private static final int MAX_CAPABILITY_VALUES = 64;
    private static final int MAX_BUFFER_BYTES = 16 * 1024 * 1024;
    private static final int MAX_TRACK_SAMPLES = 64;

    private static final int[] YUV_FORMATS = {
        MediaCodecInfo.CodecCapabilities.COLOR_FormatYUV420Flexible,
        MediaCodecInfo.CodecCapabilities.COLOR_FormatYUV420Planar,
        MediaCodecInfo.CodecCapabilities.COLOR_FormatYUV420SemiPlanar,
        MediaCodecInfo.CodecCapabilities.COLOR_FormatYUV420PackedPlanar,
        MediaCodecInfo.CodecCapabilities.COLOR_FormatYUV420PackedSemiPlanar
    };

    private VideoTracksCheck() {}

    private static native long videoTracksCheck(byte[] path, long audioFirst, long audioSecond,
            long subtitleFirst, long subtitleSecond);

    public static void run(File dir) throws Exception {
        if (dir == null || !dir.isDirectory()) {
            throw new IllegalArgumentException("missing probe dir");
        }
        File mp4 = new File(dir, "video-tracks.mp4");
        File db = new File(dir, "video-tracks.db");
        encode(mp4);
        int[] audioTracks = verifyDemux(mp4);
        byte[] path = db.getAbsolutePath().getBytes(StandardCharsets.UTF_8);
        long code = videoTracksCheck(path, audioTracks[0], audioTracks[1],
                SUBTITLE_FIRST, SUBTITLE_SECOND);
        if (code != 0) {
            throw new AssertionError("vc_video_tracks_check failed at step " + code);
        }
        QueueRestoreCheck.verifyCheckpoint(db);
    }

    private static void encode(File output) throws Exception {
        List<VideoEncoder> candidates = videoEncoderCandidates();
        if (candidates.isEmpty()) {
            throw failure("no YUV420 encoder is advertised for " + VIDEO_MIME);
        }
        StringBuilder failures = new StringBuilder();
        int attempts = 0;
        for (VideoEncoder candidate : candidates) {
            if (attempts >= MAX_ENCODER_ATTEMPTS) break;
            attempts++;
            deleteIfExists(output);
            try {
                encodeOnce(output, candidate);
                return;
            } catch (Exception error) {
                if (error instanceof InterruptedIOException) throw error;
                appendFailure(failures, candidate.name + "/0x"
                        + Integer.toHexString(candidate.colorFormat), error);
                try {
                    deleteIfExists(output);
                } catch (Exception cleanup) {
                    appendFailure(failures, "encoder cleanup", cleanup);
                }
            }
        }
        throw failure("unable to generate the multi-track fixture; " + failures);
    }

    private static void encodeOnce(File output, VideoEncoder candidate) throws Exception {
        MediaCodec video = null;
        MediaCodec[] audio = new MediaCodec[LANGUAGES.length];
        MediaMuxer muxer = null;
        boolean videoStarted = false;
        boolean[] audioStarted = new boolean[LANGUAGES.length];
        boolean muxerStarted = false;
        try {
            video = MediaCodec.createByCodecName(candidate.name);
            MediaFormat videoFormat = MediaFormat.createVideoFormat(VIDEO_MIME, WIDTH, HEIGHT);
            videoFormat.setInteger(MediaFormat.KEY_COLOR_FORMAT, candidate.colorFormat);
            videoFormat.setInteger(MediaFormat.KEY_BIT_RATE, VIDEO_BIT_RATE);
            videoFormat.setInteger(MediaFormat.KEY_FRAME_RATE, FPS);
            videoFormat.setFloat(MediaFormat.KEY_I_FRAME_INTERVAL, 1.0f);
            if (candidate.profile >= 0) {
                videoFormat.setInteger(MediaFormat.KEY_PROFILE, candidate.profile);
            }
            video.configure(videoFormat, null, null, MediaCodec.CONFIGURE_FLAG_ENCODE);
            video.start();
            videoStarted = true;
            MediaFormat videoInputFormat = video.getInputFormat();

            for (int i = 0; i < LANGUAGES.length; i++) {
                audio[i] = createAudioEncoder(LANGUAGES[i]);
                audioStarted[i] = true;
            }

            muxer = new MediaMuxer(output.getAbsolutePath(),
                    MediaMuxer.OutputFormat.MUXER_OUTPUT_MPEG_4);
            MediaCodec[] encoders = new MediaCodec[1 + LANGUAGES.length];
            encoders[0] = video;
            System.arraycopy(audio, 0, encoders, 1, LANGUAGES.length);
            int[] trackIndices = new int[encoders.length];
            Arrays.fill(trackIndices, -1);

            // Phase 1: collect every output format and add all tracks before any
            // input is fed, so no sample can arrive before the muxer starts.
            long formatDeadline = newDeadline();
            for (int e = 0; e < encoders.length; e++) {
                boolean changed = false;
                for (int step = 0; step < MAX_CODEC_STEPS && !changed; step++) {
                    checkDeadline(formatDeadline, "format of encoder " + e);
                    MediaCodec.BufferInfo info = new MediaCodec.BufferInfo();
                    int index = encoders[e].dequeueOutputBuffer(info, POLL_US);
                    if (index == MediaCodec.INFO_OUTPUT_FORMAT_CHANGED) {
                        MediaFormat format = encoders[e].getOutputFormat();
                        if (e > 0) {
                            format.setString(MediaFormat.KEY_LANGUAGE, LANGUAGES[e - 1]);
                        }
                        trackIndices[e] = muxer.addTrack(format);
                        changed = true;
                    } else if (index == MediaCodec.INFO_TRY_AGAIN_LATER) {
                        continue;
                    } else if (index >= 0) {
                        encoders[e].releaseOutputBuffer(index, false);
                        throw failure("encoder " + e + " produced data before its format change");
                    } else {
                        throw failure("encoder " + e + " dequeueOutputBuffer returned " + index);
                    }
                }
                if (!changed) throw failure("encoder " + e + " never supplied a format");
            }
            muxer.start();
            muxerStarted = true;

            // Phase 2: feed deterministic input and drain all encoders round-robin.
            EncoderState[] states = new EncoderState[encoders.length];
            for (int e = 0; e < states.length; e++) states[e] = new EncoderState();
            long drainDeadline = newDeadline();
            boolean allEos = false;
            for (int step = 0; step < MAX_CODEC_STEPS && !allEos; step++) {
                checkDeadline(drainDeadline, "drain");
                allEos = true;
                for (int e = 0; e < encoders.length; e++) {
                    EncoderState state = states[e];
                    if (!state.inputEos) {
                        int inputIndex = encoders[e].dequeueInputBuffer(POLL_US);
                        if (inputIndex >= 0) {
                            boolean eos = e == 0
                                    ? feedVideoInput(encoders[e], inputIndex, state, candidate,
                                            videoInputFormat)
                                    : feedAudioInput(encoders[e], inputIndex, state, e);
                            if (eos) state.inputEos = true;
                        } else if (inputIndex != MediaCodec.INFO_TRY_AGAIN_LATER) {
                            throw failure("encoder " + e + " dequeueInputBuffer returned "
                                    + inputIndex);
                        }
                    }
                    MediaCodec.BufferInfo info = new MediaCodec.BufferInfo();
                    int outputIndex = encoders[e].dequeueOutputBuffer(info, POLL_US);
                    if (outputIndex == MediaCodec.INFO_OUTPUT_FORMAT_CHANGED) {
                        throw failure("encoder " + e + " changed format twice");
                    }
                    if (outputIndex == MediaCodec.INFO_TRY_AGAIN_LATER
                            || outputIndex == MediaCodec.INFO_OUTPUT_BUFFERS_CHANGED) {
                        if (!state.outputEos) allEos = false;
                        continue;
                    }
                    if (outputIndex < 0) {
                        throw failure("encoder " + e + " dequeueOutputBuffer returned "
                                + outputIndex);
                    }
                    boolean eos = (info.flags & MediaCodec.BUFFER_FLAG_END_OF_STREAM) != 0;
                    try {
                        if ((info.flags & MediaCodec.BUFFER_FLAG_CODEC_CONFIG) == 0
                                && info.size > 0) {
                            ByteBuffer buffer = encoders[e].getOutputBuffer(outputIndex);
                            if (buffer == null) {
                                throw failure("encoder " + e + " output buffer is null");
                            }
                            long end = (long) info.offset + info.size;
                            if (info.offset < 0 || info.size < 0 || end > buffer.capacity()
                                    || buffer.capacity() > MAX_BUFFER_BYTES) {
                                throw failure("encoder " + e + " output bounds are invalid");
                            }
                            ByteBuffer sample = buffer.duplicate();
                            sample.clear();
                            sample.position(info.offset);
                            sample.limit((int) end);
                            muxer.writeSampleData(trackIndices[e], sample, info);
                            state.samples++;
                            if (state.samples > MAX_TRACK_SAMPLES) {
                                throw failure("encoder " + e + " produced too many samples");
                            }
                        }
                    } finally {
                        encoders[e].releaseOutputBuffer(outputIndex, false);
                    }
                    if (eos) state.outputEos = true;
                    if (!state.outputEos) allEos = false;
                }
            }
            if (!allEos) throw failure("encoders did not reach EOS within their bounds");
            if (states[0].samples != FRAME_COUNT) {
                throw failure("video encoder produced " + states[0].samples
                        + " of " + FRAME_COUNT + " frames");
            }
            for (int e = 1; e < states.length; e++) {
                if (states[e].samples < PCM_BUFFERS) {
                    throw failure("audio encoder " + e + " produced only "
                            + states[e].samples + " samples");
                }
            }
            muxer.stop();
            muxerStarted = false;
            video.stop();
            videoStarted = false;
            for (int i = 0; i < audio.length; i++) {
                audio[i].stop();
                audioStarted[i] = false;
            }
        } finally {
            if (videoStarted && video != null) {
                try { video.stop(); } catch (RuntimeException ignored) {}
            }
            if (video != null) {
                try { video.release(); } catch (RuntimeException ignored) {}
            }
            for (int i = 0; i < audio.length; i++) {
                if (audioStarted[i] && audio[i] != null) {
                    try { audio[i].stop(); } catch (RuntimeException ignored) {}
                }
                if (audio[i] != null) {
                    try { audio[i].release(); } catch (RuntimeException ignored) {}
                }
            }
            if (muxerStarted && muxer != null) {
                try { muxer.stop(); } catch (RuntimeException ignored) {}
            }
            if (muxer != null) {
                try { muxer.release(); } catch (RuntimeException ignored) {}
            }
        }
    }

    private static MediaCodec createAudioEncoder(String language) throws IOException {
        MediaCodec encoder;
        try {
            encoder = MediaCodec.createEncoderByType(AUDIO_MIME);
        } catch (IOException error) {
            throw failure("no " + AUDIO_MIME + " encoder for " + language, error);
        }
        boolean started = false;
        try {
            MediaFormat format = MediaFormat.createAudioFormat(AUDIO_MIME, RATE, CHANNELS);
            format.setInteger(MediaFormat.KEY_BIT_RATE, AUDIO_BIT_RATE);
            format.setInteger(MediaFormat.KEY_AAC_PROFILE,
                    MediaCodecInfo.CodecProfileLevel.AACObjectLC);
            format.setString(MediaFormat.KEY_LANGUAGE, language);
            encoder.configure(format, null, null, MediaCodec.CONFIGURE_FLAG_ENCODE);
            encoder.start();
            started = true;
            return encoder;
        } finally {
            if (!started) {
                try { encoder.release(); } catch (RuntimeException ignored) {}
            }
        }
    }

    // Feeds the next video frame, or queues EOS once every frame was accepted.
    // Returns true when the EOS buffer was queued.
    private static boolean feedVideoInput(MediaCodec encoder, int index, EncoderState state,
            VideoEncoder candidate, MediaFormat inputFormat) throws IOException {
        if (state.nextUnit >= FRAME_COUNT) {
            encoder.queueInputBuffer(index, 0, 0, 0, MediaCodec.BUFFER_FLAG_END_OF_STREAM);
            return true;
        }
        int size = fillVideoFrame(encoder, index, state.nextUnit, candidate, inputFormat);
        encoder.queueInputBuffer(index, 0, size, state.nextUnit * FRAME_US, 0);
        state.nextUnit++;
        return false;
    }

    private static int fillVideoFrame(MediaCodec encoder, int index, int frame,
            VideoEncoder candidate, MediaFormat inputFormat) throws IOException {
        byte value = (byte) (32 + frame * 16);
        if (candidate.colorFormat
                == MediaCodecInfo.CodecCapabilities.COLOR_FormatYUV420Flexible) {
            android.media.Image image = null;
            try {
                image = encoder.getInputImage(index);
                if (image == null) throw failure("flexible encoder returned no input Image");
                android.media.Image.Plane[] planes = image.getPlanes();
                if (planes == null || planes.length < 3 || planes.length > 4) {
                    throw failure("encoder Image has an unsupported YUV plane count");
                }
                for (android.media.Image.Plane plane : planes) {
                    ByteBuffer buffer = plane.getBuffer();
                    if (buffer == null) throw failure("YUV plane buffer is null");
                    ByteBuffer copy = buffer.duplicate();
                    copy.clear();
                    if (copy.capacity() <= 0 || copy.capacity() > MAX_BUFFER_BYTES) {
                        throw failure("YUV plane buffer has invalid capacity");
                    }
                    for (int i = 0; i < copy.capacity(); i++) copy.put(i, value);
                }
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
        if (inputFormat == null) throw failure("encoder input format is null");
        int stride = intValue(inputFormat, MediaFormat.KEY_STRIDE, WIDTH);
        int sliceHeight = intValue(inputFormat, MediaFormat.KEY_SLICE_HEIGHT, HEIGHT);
        if (stride < WIDTH || sliceHeight < HEIGHT) {
            throw failure("encoder stride " + stride + "x" + sliceHeight + " is too small");
        }
        long frameSize = (long) stride * sliceHeight * 3 / 2;
        if (frameSize <= 0 || frameSize > buffer.capacity()
                || buffer.capacity() > MAX_BUFFER_BYTES) {
            throw failure("encoder frame size " + frameSize + " exceeds its input buffer");
        }
        for (int i = 0; i < (int) frameSize; i++) buffer.put(i, value);
        return (int) frameSize;
    }

    // Feeds the next short PCM buffer, or queues EOS once every buffer was accepted.
    // Returns true when the EOS buffer was queued.
    private static boolean feedAudioInput(MediaCodec encoder, int index, EncoderState state,
            int encoderIndex) throws IOException {
        if (state.nextUnit >= PCM_BUFFERS) {
            encoder.queueInputBuffer(index, 0, 0, 0, MediaCodec.BUFFER_FLAG_END_OF_STREAM);
            return true;
        }
        ByteBuffer buffer = encoder.getInputBuffer(index);
        if (buffer == null) throw failure("audio encoder returned no input buffer");
        buffer.clear();
        int bytes = PCM_FRAMES_PER_BUFFER * 2;
        if (buffer.capacity() < bytes || buffer.capacity() > MAX_BUFFER_BYTES) {
            throw failure("audio input buffer has invalid capacity " + buffer.capacity());
        }
        buffer.order(ByteOrder.LITTLE_ENDIAN);
        double frequency = encoderIndex == 1 ? 440.0 : 554.0;
        long startFrame = (long) state.nextUnit * PCM_FRAMES_PER_BUFFER;
        for (int i = 0; i < PCM_FRAMES_PER_BUFFER; i++) {
            long frame = startFrame + i;
            short sample = (short) Math.round(
                    8000.0 * Math.sin(2.0 * Math.PI * frequency * frame / RATE));
            buffer.putShort(sample);
        }
        long presentationUs = startFrame * 1_000_000L / RATE;
        encoder.queueInputBuffer(index, 0, bytes, presentationUs, 0);
        state.nextUnit++;
        return false;
    }

    // Reopens the MP4 and proves real multi-track demuxing: exactly one AVC video
    // track and two AAC audio tracks tagged "eng" and "fra", each yielding
    // encoded packets when selected alone. Returns the discovered audio indices.
    private static int[] verifyDemux(File mp4) throws Exception {
        MediaExtractor extractor = new MediaExtractor();
        try {
            extractor.setDataSource(mp4.getAbsolutePath());
            int count = extractor.getTrackCount();
            if (count != 3) throw failure("expected 3 tracks, found " + count);
            int videoTrack = -1;
            int[] audioTracks = { -1, -1 };
            for (int track = 0; track < count; track++) {
                MediaFormat format = extractor.getTrackFormat(track);
                String mime = format.getString(MediaFormat.KEY_MIME);
                if (VIDEO_MIME.equals(mime)) {
                    if (videoTrack >= 0) throw failure("duplicate video track");
                    if (intValue(format, MediaFormat.KEY_WIDTH, -1) != WIDTH
                            || intValue(format, MediaFormat.KEY_HEIGHT, -1) != HEIGHT) {
                        throw failure("video track dimensions mismatch");
                    }
                    videoTrack = track;
                } else if (AUDIO_MIME.equals(mime)) {
                    if (intValue(format, MediaFormat.KEY_SAMPLE_RATE, -1) != RATE
                            || intValue(format, MediaFormat.KEY_CHANNEL_COUNT, -1) != CHANNELS) {
                        throw failure("audio track format mismatch");
                    }
                    String language = format.containsKey(MediaFormat.KEY_LANGUAGE)
                            ? format.getString(MediaFormat.KEY_LANGUAGE) : "";
                    int slot = "eng".equals(language) ? 0 : "fra".equals(language) ? 1 : -1;
                    if (slot < 0) throw failure("unexpected audio language " + language);
                    if (audioTracks[slot] >= 0) throw failure("duplicate " + language + " track");
                    audioTracks[slot] = track;
                } else {
                    throw failure("unexpected track mime " + mime);
                }
            }
            if (videoTrack < 0) throw failure("no video track in the fixture");
            if (audioTracks[0] < 0 || audioTracks[1] < 0) {
                throw failure("missing eng/fra audio track in the fixture");
            }
            int[] tracks = { videoTrack, audioTracks[0], audioTracks[1] };
            String[] labels = { "video", "eng", "fra" };
            int[] expected = { FRAME_COUNT, PCM_BUFFERS, PCM_BUFFERS };
            for (int i = 0; i < tracks.length; i++) {
                int samples = readTrackSamples(extractor, tracks[i], labels[i]);
                if (i == 0) {
                    if (samples != expected[i]) {
                        throw failure("video track yielded " + samples + " samples, expected "
                                + expected[i]);
                    }
                } else if (samples < expected[i]) {
                    throw failure(labels[i] + " track yielded only " + samples + " samples");
                }
            }
            return audioTracks;
        } finally {
            try { extractor.release(); } catch (RuntimeException ignored) {}
        }
    }

    private static int readTrackSamples(MediaExtractor extractor, int track, String label)
            throws IOException {
        extractor.selectTrack(track);
        try {
            ByteBuffer buffer = ByteBuffer.allocate(1024 * 1024);
            int samples = 0;
            while (true) {
                buffer.clear();
                int size = extractor.readSampleData(buffer, 0);
                if (size < 0) break;
                if (size == 0) throw failure(label + " track returned an empty sample");
                if (extractor.getSampleTrackIndex() != track) {
                    throw failure(label + " sample came from another track");
                }
                if (extractor.getSampleTime() < 0) {
                    throw failure(label + " sample has a negative timestamp");
                }
                samples++;
                if (samples > MAX_TRACK_SAMPLES) {
                    throw failure(label + " track returned too many samples");
                }
                if (!extractor.advance()) break;
            }
            if (samples == 0) throw failure(label + " track returned no samples");
            return samples;
        } finally {
            extractor.unselectTrack(track);
        }
    }

    private static List<VideoEncoder> videoEncoderCandidates() throws IOException {
        MediaCodecInfo[] infos;
        try {
            infos = new MediaCodecList(MediaCodecList.ALL_CODECS).getCodecInfos();
        } catch (RuntimeException error) {
            throw failure("cannot enumerate MediaCodec codecs", error);
        }
        ArrayList<VideoEncoder> result = new ArrayList<>();
        Set<String> seen = new HashSet<>();
        for (int i = 0; i < infos.length && i < MAX_CODEC_INFOS
                && result.size() < MAX_CODEC_CANDIDATES; i++) {
            MediaCodecInfo info = infos[i];
            if (!info.isEncoder()) continue;
            MediaCodecInfo.CodecCapabilities capabilities;
            try {
                capabilities = info.getCapabilitiesForType(VIDEO_MIME);
            } catch (RuntimeException error) {
                continue;
            }
            if (capabilities == null) continue;
            int profile = baselineProfile(capabilities);
            for (int colorFormat : YUV_FORMATS) {
                if (!supports(capabilities.colorFormats, colorFormat)) continue;
                String key = info.getName() + "/" + colorFormat;
                if (seen.add(key)) {
                    result.add(new VideoEncoder(info.getName(), colorFormat, profile));
                }
                if (result.size() >= MAX_CODEC_CANDIDATES) break;
            }
        }
        return result;
    }

    private static int baselineProfile(MediaCodecInfo.CodecCapabilities capabilities) {
        if (capabilities.profileLevels == null) return -1;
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

    private static void deleteIfExists(File file) throws IOException {
        if (file.exists() && !file.delete()) {
            throw failure("cannot remove generated file " + file);
        }
    }

    private static long newDeadline() {
        return System.nanoTime() + CODEC_TIMEOUT_MS * 1_000_000L;
    }

    private static void checkDeadline(long deadline, String stage) throws IOException {
        if (System.nanoTime() - deadline >= 0) {
            throw failure(stage + " exceeded " + CODEC_TIMEOUT_MS + " ms");
        }
    }

    private static void appendFailure(StringBuilder failures, String label, Throwable error) {
        if (failures.length() >= 4_000) return;
        String detail = error.toString();
        if (detail.length() > 360) detail = detail.substring(0, 360);
        failures.append("; ").append(label).append(": ").append(detail);
    }

    private static IOException failure(String message) {
        return new IOException("VideoTracksCheck: " + message);
    }

    private static IOException failure(String message, Throwable cause) {
        return new IOException("VideoTracksCheck: " + message, cause);
    }

    private static final class VideoEncoder {
        final String name;
        final int colorFormat;
        final int profile;

        VideoEncoder(String name, int colorFormat, int profile) {
            this.name = name;
            this.colorFormat = colorFormat;
            this.profile = profile;
        }
    }

    private static final class EncoderState {
        boolean inputEos;
        boolean outputEos;
        int nextUnit;
        int samples;
    }
}
