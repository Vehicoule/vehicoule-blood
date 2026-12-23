package org.vehicoule.mediacheck;

import java.io.File;
import java.io.IOException;
import java.io.InputStream;
import java.io.OutputStream;
import java.net.HttpURLConnection;
import java.net.InetAddress;
import java.net.ServerSocket;
import java.net.Socket;
import java.net.URL;
import java.nio.ByteBuffer;
import java.nio.ByteOrder;
import java.nio.charset.StandardCharsets;
import java.nio.file.Files;
import java.security.MessageDigest;
import java.util.Arrays;
import java.util.concurrent.atomic.AtomicInteger;

/**
 * Real loopback HTTP download transfer, verified offline copy, file loss and
 * live HTTP Range stream fallback on Android 14. Generates a deterministic
 * 2-second stereo 44.1 kHz 16-bit WAV in memory, serves it from a real
 * loopback HTTP/1.1 ServerSocket on 127.0.0.1 (full 200 OK and Range 206
 * Partial Content), downloads the whole file over HttpURLConnection, verifies
 * the SHA-256 and every PCM sample up to 700 ms, deletes the offline copy,
 * then resumes from a real HTTP Range request starting exactly at 700 ms and
 * verifies every frame up to 1400 ms. Finally drives Blood's download
 * fallback state machine over JNI against a SQLite v5 checkpoint.
 *
 * The caller supplies a unique, empty, existing private directory and invokes
 * {@link #run(File)} on a worker thread. Any failure throws a descriptive
 * exception; success returns normally.
 */
public final class DownloadFallbackCheck {
    private static final int RATE = 44100;
    private static final int CHANNELS = 2;
    private static final int FRAME_BYTES = CHANNELS * 2;
    private static final int FRAMES = RATE * 2;
    private static final int PCM_BYTES = FRAMES * FRAME_BYTES;
    private static final int TOTAL_BYTES = 44 + PCM_BYTES;
    private static final int OFFLINE_MS = 700;
    private static final int STREAM_MS = 1400;
    private static final int OFFLINE_FRAME = RATE * OFFLINE_MS / 1000;
    private static final int STREAM_FRAME = RATE * STREAM_MS / 1000;
    private static final int TOLERANCE = 2;
    private static final int SOCKET_TIMEOUT_MS = 10000;
    private static final int CONNECT_TIMEOUT_MS = 5000;
    private static final int READ_TIMEOUT_MS = 10000;
    private static final int IO_BUFFER_BYTES = 8192;
    private static final int MAX_HEADER_BYTES = 8192;
    private static final byte[] SQLITE_MAGIC = "SQLite format 3\0".getBytes(StandardCharsets.UTF_8);

    private DownloadFallbackCheck() {}

    private static native long downloadFallbackCheck(byte[] path, long downloadBytes,
            long offlineMs, long streamMs);

    // Same deterministic stereo sweep as AudioCheck: distinct left/right
    // channels expose offsets of whole tone periods.
    private static short sample(int frame, int channel) {
        double t = (double) frame / RATE;
        double phase = (440 + 110 * (double) channel) * t + 60 * t * t;
        return (short) Math.round(24000 * Math.sin(2 * Math.PI * phase));
    }

    private static byte[] generateWav() {
        ByteBuffer buffer = ByteBuffer.allocate(TOTAL_BYTES).order(ByteOrder.LITTLE_ENDIAN);
        buffer.put((byte) 'R').put((byte) 'I').put((byte) 'F').put((byte) 'F');
        buffer.putInt(36 + PCM_BYTES);
        buffer.put((byte) 'W').put((byte) 'A').put((byte) 'V').put((byte) 'E');
        buffer.put((byte) 'f').put((byte) 'm').put((byte) 't').put((byte) ' ');
        buffer.putInt(16);
        buffer.putShort((short) 1);
        buffer.putShort((short) CHANNELS);
        buffer.putInt(RATE);
        buffer.putInt(RATE * FRAME_BYTES);
        buffer.putShort((short) FRAME_BYTES);
        buffer.putShort((short) 16);
        buffer.put((byte) 'd').put((byte) 'a').put((byte) 't').put((byte) 'a');
        buffer.putInt(PCM_BYTES);
        for (int frame = 0; frame < FRAMES; frame++) {
            for (int channel = 0; channel < CHANNELS; channel++) {
                buffer.putShort(sample(frame, channel));
            }
        }
        return buffer.array();
    }

    private static byte[] sha256(byte[] data) throws Exception {
        return MessageDigest.getInstance("SHA-256").digest(data);
    }

    private static void require(boolean condition, String message) throws Exception {
        if (!condition) throw new Exception(message);
    }

    /** Verifies PCM frames [startFrame, endFrame) against the fixture. */
    private static void verifyPcm(byte[] pcm, int pcmOffset, int startFrame, int endFrame,
            String label) throws Exception {
        ByteBuffer buffer = ByteBuffer.wrap(pcm).order(ByteOrder.LITTLE_ENDIAN);
        for (int frame = startFrame; frame < endFrame; frame++) {
            int offset = pcmOffset + (frame - startFrame) * FRAME_BYTES;
            if (offset < 0 || offset + FRAME_BYTES > pcm.length) {
                throw new Exception(label + ": no data for frame " + frame);
            }
            for (int channel = 0; channel < CHANNELS; channel++) {
                short actual = buffer.getShort(offset + channel * 2);
                short expected = sample(frame, channel);
                if (Math.abs((int) actual - (int) expected) > TOLERANCE) {
                    throw new Exception(label + ": sample mismatch at frame " + frame
                            + " channel " + channel + ": expected " + expected
                            + ", got " + actual);
                }
            }
        }
    }

    /**
     * A minimal HTTP/1.1 loopback server on 127.0.0.1 serving one WAV over
     * full 200 OK and Range 206 Partial Content. Runs on a daemon thread with
     * bounded socket timeouts; close() stops the accept loop and joins.
     */
    private static final class TrackServer implements AutoCloseable {
        private final ServerSocket server;
        private final Thread thread;
        private final byte[] wav;
        private final AtomicInteger fullRequests = new AtomicInteger();
        private final AtomicInteger rangeRequests = new AtomicInteger();
        private volatile boolean running = true;

        TrackServer(byte[] wav) throws IOException {
            this.wav = wav;
            this.server = new ServerSocket(0, 4, InetAddress.getByName("127.0.0.1"));
            this.server.setSoTimeout(SOCKET_TIMEOUT_MS);
            this.thread = new Thread(this::serve, "track-server");
            this.thread.setDaemon(true);
            this.thread.start();
        }

        int port() {
            return server.getLocalPort();
        }

        int fullCount() {
            return fullRequests.get();
        }

        int rangeCount() {
            return rangeRequests.get();
        }

        private void serve() {
            while (running) {
                try {
                    Socket socket = server.accept();
                    socket.setSoTimeout(SOCKET_TIMEOUT_MS);
                    handle(socket);
                } catch (java.net.SocketTimeoutException timeout) {
                    // Accept timed out; re-check running and continue.
                } catch (IOException error) {
                    if (running) {
                        android.util.Log.w("MediaCheck", "track server accept: " + error);
                    }
                }
            }
        }

        private void handle(Socket socket) {
            try (socket) {
                InputStream in = socket.getInputStream();
                OutputStream out = socket.getOutputStream();
                String requestLine = readLine(in);
                if (requestLine == null) return;
                String[] parts = requestLine.split(" ");
                if (parts.length < 2 || !"GET".equals(parts[0])) return;
                if (!"/track.wav".equals(parts[1])) {
                    writeHeaders(out, 404, "Not Found", 0, null);
                    out.flush();
                    return;
                }
                String rangeHeader = null;
                String line;
                int headerBytes = requestLine.length();
                while ((line = readLine(in)) != null && !line.isEmpty()) {
                    headerBytes += line.length() + 2;
                    if (headerBytes > MAX_HEADER_BYTES) return;
                    if (line.toLowerCase(java.util.Locale.US).startsWith("range:")) {
                        rangeHeader = line.substring(6).trim();
                    }
                }
                if (rangeHeader != null && rangeHeader.startsWith("bytes=")) {
                    String spec = rangeHeader.substring(6);
                    int dash = spec.indexOf('-');
                    if (dash > 0) {
                        try {
                            long start = Long.parseLong(spec.substring(0, dash));
                            if (start >= 0 && start < wav.length) {
                                rangeRequests.incrementAndGet();
                                int length = wav.length - (int) start;
                                String contentRange = "bytes " + start + "-"
                                        + (wav.length - 1) + "/" + wav.length;
                                writeHeaders(out, 206, "Partial Content", length, contentRange);
                                out.write(wav, (int) start, length);
                                out.flush();
                                return;
                            }
                        } catch (NumberFormatException ignored) {
                            // Fall through to the full response.
                        }
                    }
                }
                fullRequests.incrementAndGet();
                writeHeaders(out, 200, "OK", wav.length, null);
                out.write(wav, 0, wav.length);
                out.flush();
            } catch (IOException ignored) {
                // Client disconnected mid-response; the request counters
                // still record what was served.
            }
        }

        private void writeHeaders(OutputStream out, int code, String message, int contentLength,
                String contentRange) throws IOException {
            StringBuilder sb = new StringBuilder();
            sb.append("HTTP/1.1 ").append(code).append(' ').append(message).append("\r\n");
            sb.append("Content-Type: audio/wav\r\n");
            sb.append("Content-Length: ").append(contentLength).append("\r\n");
            if (contentRange != null) {
                sb.append("Content-Range: ").append(contentRange).append("\r\n");
            }
            sb.append("Connection: close\r\n\r\n");
            out.write(sb.toString().getBytes(StandardCharsets.US_ASCII));
        }

        private String readLine(InputStream in) throws IOException {
            StringBuilder sb = new StringBuilder();
            int c;
            while ((c = in.read()) != -1) {
                if (c == '\n') break;
                if (c != '\r') sb.append((char) c);
                if (sb.length() > MAX_HEADER_BYTES) return null;
            }
            if (c == -1 && sb.length() == 0) return null;
            return sb.toString();
        }

        @Override
        public void close() throws IOException {
            running = false;
            server.close();
            try {
                thread.join(3000);
            } catch (InterruptedException interrupted) {
                Thread.currentThread().interrupt();
            }
        }
    }

    public static void run(File dir) throws Exception {
        if (dir == null || !dir.isDirectory()) {
            throw new IllegalArgumentException("missing probe dir");
        }
        File offline = new File(dir, "offline-copy.wav");
        File db = new File(dir, "fallback.db");

        byte[] wav = generateWav();
        require(wav.length == TOTAL_BYTES,
                "generated WAV is " + wav.length + " bytes, expected " + TOTAL_BYTES);
        byte[] digest = sha256(wav);

        try (TrackServer server = new TrackServer(wav)) {
            String base = "http://127.0.0.1:" + server.port() + "/track.wav";

            // Phase A: real HTTP download of the full file.
            HttpURLConnection connection = (HttpURLConnection) new URL(base).openConnection();
            connection.setConnectTimeout(CONNECT_TIMEOUT_MS);
            connection.setReadTimeout(READ_TIMEOUT_MS);
            long transferred = 0;
            try (InputStream in = connection.getInputStream();
                    OutputStream out = Files.newOutputStream(offline.toPath())) {
                require(connection.getResponseCode() == 200,
                        "full GET returned " + connection.getResponseCode());
                byte[] chunk = new byte[IO_BUFFER_BYTES];
                int read;
                while ((read = in.read(chunk)) != -1) {
                    out.write(chunk, 0, read);
                    transferred += read;
                }
            } finally {
                connection.disconnect();
            }
            require(transferred == TOTAL_BYTES,
                    "downloaded " + transferred + " bytes, expected " + TOTAL_BYTES);
            require(server.fullCount() == 1,
                    "expected 1 full request, server saw " + server.fullCount());
            require(server.rangeCount() == 0,
                    "unexpected range request during download: " + server.rangeCount());
            byte[] downloadedDigest = sha256(Files.readAllBytes(offline.toPath()));
            require(Arrays.equals(digest, downloadedDigest),
                    "SHA-256 mismatch after HTTP download");

            // Phase B: verify the offline PCM up to 700 ms (frame 30,870).
            // A WAV holds raw PCM, so reading the bytes past the 44-byte
            // header is the decoded sample data.
            byte[] offlineBytes = Files.readAllBytes(offline.toPath());
            require(offlineBytes.length == TOTAL_BYTES,
                    "offline copy is " + offlineBytes.length + " bytes");
            verifyPcm(offlineBytes, 44, 0, OFFLINE_FRAME, "offline");

            // Phase C: lose the offline file; reopening must refuse.
            require(offline.delete(), "could not delete " + offline);
            require(!offline.exists(), "offline file still exists after delete");
            try {
                Files.readAllBytes(offline.toPath());
                throw new Exception("reopening the deleted offline copy did not throw");
            } catch (IOException expected) {
                // Refused, as required.
            }

            // Phase D: live HTTP Range stream fallback starting exactly at
            // 700 ms (byte 44 + 30870 * 4), verifying frames up to 1400 ms.
            long rangeStart = 44 + (long) OFFLINE_FRAME * FRAME_BYTES;
            HttpURLConnection range = (HttpURLConnection) new URL(base).openConnection();
            range.setConnectTimeout(CONNECT_TIMEOUT_MS);
            range.setReadTimeout(READ_TIMEOUT_MS);
            range.setRequestProperty("Range", "bytes=" + rangeStart + "-");
            byte[] streamed;
            try {
                int code = range.getResponseCode();
                require(code == 206, "range GET returned " + code + ", expected 206");
                String contentRange = range.getHeaderField("Content-Range");
                require(contentRange != null
                        && contentRange.startsWith("bytes " + rangeStart + "-"),
                        "bad Content-Range: " + contentRange);
                try (InputStream in = range.getInputStream()) {
                    streamed = readAll(in);
                }
            } finally {
                range.disconnect();
            }
            require(server.rangeCount() == 1,
                    "expected 1 range request, server saw " + server.rangeCount());
            require(server.fullCount() == 1,
                    "full request count changed during range fallback: " + server.fullCount());
            int streamFrames = STREAM_FRAME - OFFLINE_FRAME;
            int streamBytes = streamFrames * FRAME_BYTES;
            require(streamed.length >= streamBytes,
                    "range stream yielded " + streamed.length + " bytes, expected at least "
                            + streamBytes);
            verifyPcm(streamed, 0, OFFLINE_FRAME, STREAM_FRAME, "stream");

            // Phase E: Blood state machine + SQLite v5 restart over JNI.
            byte[] path = db.getAbsolutePath().getBytes(StandardCharsets.UTF_8);
            long code = downloadFallbackCheck(path, TOTAL_BYTES, OFFLINE_MS, STREAM_MS);
            require(code == 0, "vc_download_fallback_check failed at step " + code);
            verifyCheckpoint(db);
        } finally {
            Files.deleteIfExists(offline.toPath());
            Files.deleteIfExists(db.toPath());
        }
        System.out.println("PASS HTTP download " + TOTAL_BYTES + " bytes, SHA-256 verified,"
                + " offline PCM to " + OFFLINE_MS + " ms, file lost, range stream "
                + OFFLINE_MS + "-" + STREAM_MS + " ms, Blood fallback + SQLite v5 restart");
    }

    private static byte[] readAll(InputStream in) throws IOException {
        java.io.ByteArrayOutputStream out = new java.io.ByteArrayOutputStream();
        byte[] chunk = new byte[IO_BUFFER_BYTES];
        int read;
        while ((read = in.read(chunk)) != -1) {
            out.write(chunk, 0, read);
        }
        return out.toByteArray();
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
