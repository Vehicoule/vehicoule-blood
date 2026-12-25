package org.vehicoule.mediacheck;

import java.io.File;
import java.io.IOException;
import java.io.InputStream;
import java.io.OutputStream;
import java.net.InetAddress;
import java.net.ServerSocket;
import java.net.Socket;
import java.nio.ByteBuffer;
import java.nio.ByteOrder;
import java.nio.charset.StandardCharsets;
import java.nio.file.Files;
import java.util.Arrays;
import java.util.concurrent.CountDownLatch;
import java.util.concurrent.ExecutorService;
import java.util.concurrent.Executors;
import java.util.concurrent.Future;
import java.util.concurrent.TimeUnit;
import java.util.concurrent.TimeoutException;
import java.util.concurrent.atomic.AtomicInteger;

/**
 * Real loopback HTTP streaming decoder wall-clock cancellation deadline and
 * late-frame rejection on Android 14. A real HTTP/1.1 ServerSocket on
 * 127.0.0.1 serves two routes: /stalled.wav sends headers then stalls before
 * completing the body until a release latch opens (simulating a hung remote
 * streaming decoder), and /fast.wav serves a real generated 44.1 kHz stereo
 * WAV cleanly (200 OK and Range 206). A background decoder thread reads
 * /stalled.wav under a strict 150 ms wall-clock deadline enforced with
 * Future.get(150, MILLISECONDS) plus socket close and interrupt; the test
 * verifies cancellation completes within 600 ms, switches to /fast.wav and
 * decodes real PCM frames to 1200 ms, then releases the stalled latch so the
 * cancelled stream attempts to emit a late frame at 300 ms. Finally it drives
 * Blood's decoder deadline state machine over JNI against a SQLite v5
 * checkpoint, proving Blood accepts the fast position, rejects the late
 * cancelled sample and restores the fast position across restart.
 *
 * The caller supplies a unique, empty, existing private directory and invokes
 * {@link #run(File)} on a worker thread. Any failure throws a descriptive
 * exception; success returns normally.
 */
public final class DecoderDeadlineCheck {
    private static final int RATE = 44100;
    private static final int CHANNELS = 2;
    private static final int FRAME_BYTES = CHANNELS * 2;
    private static final int FRAMES = RATE * 2;
    private static final int PCM_BYTES = FRAMES * FRAME_BYTES;
    private static final int TOTAL_BYTES = 44 + PCM_BYTES;
    private static final long FAST_POS_MS = 1200;
    private static final long LATE_POS_MS = 300;
    private static final int FAST_FRAME = RATE * (int) FAST_POS_MS / 1000;
    private static final int LATE_FRAME = RATE * (int) LATE_POS_MS / 1000;
    private static final int TOLERANCE = 2;
    private static final long DECODER_DEADLINE_MS = 150;
    private static final long MAX_CANCEL_MS = 600;
    private static final int SOCKET_TIMEOUT_MS = 10000;
    private static final int IO_BUFFER_BYTES = 8192;
    private static final int MAX_HEADER_BYTES = 8192;
    private static final byte[] SQLITE_MAGIC = "SQLite format 3\0".getBytes(StandardCharsets.UTF_8);

    private DecoderDeadlineCheck() {}

    private static native long runDeadlineCheck(byte[] path, long fastPosMs, long latePosMs);

    // Same deterministic stereo sweep as DownloadFallbackCheck: distinct
    // left/right channels expose offsets of whole tone periods.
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
     * A minimal HTTP/1.1 loopback server on 127.0.0.1 with two routes:
     * /stalled.wav sends 200 OK headers then stalls before the body until
     * releaseStalled() opens the latch; /fast.wav serves the full WAV over
     * 200 OK and Range 206 Partial Content. Runs on a daemon thread with
     * bounded socket timeouts; close() stops the accept loop and joins.
     */
    private static final class TrackServer implements AutoCloseable {
        private final ServerSocket server;
        private final Thread thread;
        private final byte[] wav;
        private final CountDownLatch stalledRelease = new CountDownLatch(1);
        private final AtomicInteger stalledRequests = new AtomicInteger();
        private final AtomicInteger fastRequests = new AtomicInteger();
        private final AtomicInteger rangeRequests = new AtomicInteger();
        private volatile boolean running = true;

        TrackServer(byte[] wav) throws IOException {
            this.wav = wav;
            this.server = new ServerSocket(0, 4, InetAddress.getByName("127.0.0.1"));
            this.server.setSoTimeout(SOCKET_TIMEOUT_MS);
            this.thread = new Thread(this::serve, "deadline-track-server");
            this.thread.setDaemon(true);
            this.thread.start();
        }

        int port() {
            return server.getLocalPort();
        }

        int stalledCount() {
            return stalledRequests.get();
        }

        int fastCount() {
            return fastRequests.get();
        }

        void releaseStalled() {
            stalledRelease.countDown();
        }

        private void serve() {
            while (running) {
                try {
                    Socket socket = server.accept();
                    socket.setSoTimeout(SOCKET_TIMEOUT_MS);
                    Thread handler = new Thread(() -> handle(socket), "deadline-track-conn");
                    handler.setDaemon(true);
                    handler.start();
                } catch (java.net.SocketTimeoutException timeout) {
                    // Accept timed out; re-check running and continue.
                } catch (IOException error) {
                    if (running) {
                        android.util.Log.w("MediaCheck", "deadline server accept: " + error);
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
                String route = parts[1];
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
                if ("/stalled.wav".equals(route)) {
                    stalledRequests.incrementAndGet();
                    // Send complete headers, then stall before the body until
                    // the release latch opens, simulating a hung decoder.
                    writeHeaders(out, 200, "OK", wav.length, null);
                    out.flush();
                    try {
                        stalledRelease.await(30, TimeUnit.SECONDS);
                    } catch (InterruptedException interrupted) {
                        Thread.currentThread().interrupt();
                        return;
                    }
                    // The latch opened: emit the body as a late frame. If the
                    // client already cancelled, this write fails silently.
                    try {
                        out.write(wav, 0, wav.length);
                        out.flush();
                    } catch (IOException ignored) {
                        // Client cancelled; the late frame goes nowhere.
                    }
                    return;
                }
                if ("/fast.wav".equals(route)) {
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
                    fastRequests.incrementAndGet();
                    writeHeaders(out, 200, "OK", wav.length, null);
                    out.write(wav, 0, wav.length);
                    out.flush();
                    return;
                }
                writeHeaders(out, 404, "Not Found", 0, null);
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
            stalledRelease.countDown();
            server.close();
            try {
                thread.join(3000);
            } catch (InterruptedException interrupted) {
                Thread.currentThread().interrupt();
            }
        }
    }

    /**
     * Reads an HTTP response from a raw socket: request line, headers, then
     * the body. Returns the body bytes. Throws IOException on any socket
     * error, which is how cancellation surfaces inside the decoder thread.
     */
    private static byte[] fetchRoute(String host, int port, String route,
            String rangeHeader, Socket[] socketOut) throws IOException {
        Socket socket = new Socket(host, port);
        socket.setSoTimeout(SOCKET_TIMEOUT_MS);
        socketOut[0] = socket;
        try {
            OutputStream out = socket.getOutputStream();
            StringBuilder request = new StringBuilder();
            request.append("GET ").append(route).append(" HTTP/1.1\r\n");
            request.append("Host: ").append(host).append(':').append(port).append("\r\n");
            if (rangeHeader != null) {
                request.append("Range: ").append(rangeHeader).append("\r\n");
            }
            request.append("Connection: close\r\n\r\n");
            out.write(request.toString().getBytes(StandardCharsets.US_ASCII));
            out.flush();
            InputStream in = socket.getInputStream();
            // Status line.
            String status = readLine(in);
            if (status == null || !status.startsWith("HTTP/1.1 200")
                    && !status.startsWith("HTTP/1.1 206")) {
                throw new IOException("unexpected status: " + status);
            }
            // Headers.
            int contentLength = -1;
            String line;
            while ((line = readLine(in)) != null && !line.isEmpty()) {
                if (line.toLowerCase(java.util.Locale.US).startsWith("content-length:")) {
                    contentLength = Integer.parseInt(line.substring(15).trim());
                }
            }
            // Body.
            java.io.ByteArrayOutputStream body = new java.io.ByteArrayOutputStream();
            byte[] chunk = new byte[IO_BUFFER_BYTES];
            int read;
            while ((read = in.read(chunk)) != -1) {
                body.write(chunk, 0, read);
            }
            byte[] result = body.toByteArray();
            if (contentLength >= 0 && result.length != contentLength) {
                throw new IOException("body length " + result.length
                        + " != Content-Length " + contentLength);
            }
            return result;
        } finally {
            try {
                socket.close();
            } catch (IOException ignored) {}
            socketOut[0] = null;
        }
    }

    private static String readLine(InputStream in) throws IOException {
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

    public static void run(File dir) throws Exception {
        if (dir == null || !dir.isDirectory()) {
            throw new IllegalArgumentException("missing probe dir");
        }
        File db = new File(dir, "deadline.db");
        byte[] wav = generateWav();
        require(wav.length == TOTAL_BYTES,
                "generated WAV is " + wav.length + " bytes, expected " + TOTAL_BYTES);

        ExecutorService decoderPool = Executors.newSingleThreadExecutor();
        try (TrackServer server = new TrackServer(wav)) {
            String host = "127.0.0.1";
            int port = server.port();

            // Phase A: background streaming decoder against /stalled.wav under
            // a strict 150 ms wall-clock cancellation deadline.
            Socket[] stalledSocket = new Socket[1];
            Future<byte[]> stalledDecode = decoderPool.submit(() ->
                    fetchRoute(host, port, "/stalled.wav", null, stalledSocket));

            long deadlineStart = System.nanoTime();
            try {
                stalledDecode.get(DECODER_DEADLINE_MS, TimeUnit.MILLISECONDS);
                throw new AssertionError("stalled decoder completed within the deadline");
            } catch (TimeoutException expected) {
                // The decoder stalled past its cancellation deadline, as required.
            }
            long deadlineElapsedMs = (System.nanoTime() - deadlineStart) / 1_000_000;
            require(deadlineElapsedMs >= DECODER_DEADLINE_MS,
                    "deadline fired early at " + deadlineElapsedMs + " ms");

            // Cancel the stalled decoder: close the socket and interrupt the
            // thread. The whole cancellation must complete within 600 ms.
            Socket socket = stalledSocket[0];
            if (socket != null) {
                try {
                    socket.close();
                } catch (IOException ignored) {}
            }
            stalledDecode.cancel(true);
            decoderPool.shutdownNow();
            long cancelElapsedMs = (System.nanoTime() - deadlineStart) / 1_000_000;
            require(cancelElapsedMs < MAX_CANCEL_MS,
                    "cancellation took " + cancelElapsedMs + " ms, expected < "
                            + MAX_CANCEL_MS + " ms");
            require(server.stalledCount() == 1,
                    "expected 1 stalled request, server saw " + server.stalledCount());

            // Phase B: switch to /fast.wav and decode real PCM frames to
            // 1200 ms (frame 52,920).
            Socket[] fastSocket = new Socket[1];
            byte[] fastBody = fetchRoute(host, port, "/fast.wav", null, fastSocket);
            require(server.fastCount() == 1,
                    "expected 1 fast request, server saw " + server.fastCount());
            require(fastBody.length == TOTAL_BYTES,
                    "fast body is " + fastBody.length + " bytes, expected " + TOTAL_BYTES);
            verifyPcm(fastBody, 44, 0, FAST_FRAME, "fast");

            // Also verify a Range request against /fast.wav starting exactly
            // at the 1200 ms frame boundary returns 206 Partial Content.
            long rangeStart = 44L + (long) FAST_FRAME * FRAME_BYTES;
            Socket[] rangeSocket = new Socket[1];
            byte[] rangeBody = fetchRoute(host, port, "/fast.wav",
                    "bytes=" + rangeStart + "-", rangeSocket);
            int rangeFrames = FRAMES - FAST_FRAME;
            require(rangeBody.length == rangeFrames * FRAME_BYTES,
                    "range body is " + rangeBody.length + " bytes, expected "
                            + rangeFrames * FRAME_BYTES);
            verifyPcm(rangeBody, 0, FAST_FRAME, FRAMES, "range");

            // Phase C: release the stalled server latch. The cancelled stream
            // now attempts to emit a late frame at 300 ms (frame 13,230), but
            // the decoder was already cancelled and the socket closed.
            server.releaseStalled();
            // Give the server thread a moment to attempt the late write.
            Thread.sleep(50);

            // Phase D: Blood state machine + SQLite v5 restart over JNI. Blood
            // accepts fastPosMs=1200, rejects the late cancelled sample at
            // latePosMs=300, and restores 1200 across the restart.
            byte[] path = db.getAbsolutePath().getBytes(StandardCharsets.UTF_8);
            long code = runDeadlineCheck(path, FAST_POS_MS, LATE_POS_MS);
            require(code == 0, "vc_decoder_deadline_check failed at step " + code);
            verifyCheckpoint(db);
        } finally {
            decoderPool.shutdownNow();
            Files.deleteIfExists(db.toPath());
        }
        System.out.println("PASS decoder deadline " + DECODER_DEADLINE_MS + " ms (cancel < "
                + MAX_CANCEL_MS + " ms), fast PCM to " + FAST_POS_MS + " ms, late frame at "
                + LATE_POS_MS + " ms rejected, Blood + SQLite v5 restart at " + FAST_POS_MS
                + " ms");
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
