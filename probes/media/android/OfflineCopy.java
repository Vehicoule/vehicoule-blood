package org.vehicoule.mediacheck;

import java.io.BufferedInputStream;
import java.io.File;
import java.io.FileInputStream;
import java.io.FileOutputStream;
import java.io.IOException;
import java.io.InputStream;
import java.nio.file.Files;
import java.nio.charset.StandardCharsets;
import java.security.MessageDigest;
import java.security.NoSuchAlgorithmException;
import java.util.Arrays;
import java.util.Objects;
import java.util.concurrent.atomic.AtomicInteger;
import java.util.function.BooleanSupplier;

/** Publishes generated media inside an app-private directory with Android 30+ exclusive rename. */
public final class OfflineCopy {
    private static final int CHUNK_BYTES = 65536;
    private static final int SHA256_BYTES = 32;
    private static final int FIXTURE_BYTES = 200000;
    private static final int FIXTURE_SEED = 0x9E3779B9;

    private OfflineCopy() {}

    private static native int publishExclusive(byte[] from, byte[] to);

    private static native long begin(int kind);
    private static native boolean complete(long handle, long bytes);
    private static native long end(long handle, boolean published);

    // Generated originals are the trusted reference for this local probe.
    static void publishFixture(int kind, File source, File destination) throws IOException {
        long size = source.length();
        if (size <= 0 || size > 8 * 1024 * 1024) throw new IOException("invalid fixture size");
        publish(kind, source, destination, size, digestFile(source, size), () -> true);
    }

    private static byte[] digestFile(File file, long expectedBytes) throws IOException {
        MessageDigest digest = newSha256();
        long remaining = expectedBytes;
        byte[] buffer = new byte[CHUNK_BYTES];
        try (InputStream input = new FileInputStream(file)) {
            for (int n; (n = input.read(buffer)) != -1;) {
                if (n == 0 || n > remaining) throw new IOException("invalid read size");
                digest.update(buffer, 0, n);
                remaining -= n;
            }
        }
        if (remaining != 0) throw new IOException("truncated file");
        return digest.digest();
    }

    // Authorization is sampled at admission, per chunk and just before publication.
    private static void publish(int kind, File source, File destination, long expectedBytes,
            byte[] expectedSha256, BooleanSupplier authorized) throws IOException {
        long handle = begin(kind);
        if (handle == 0) throw new AssertionError("Download start refused");
        boolean published = false;
        try {
            transfer(handle, source, destination, expectedBytes, expectedSha256, authorized);
            published = true;
        } finally {
            long resolved = end(handle, published);
            if (resolved != (published ? kind : 0)) throw new AssertionError("Wrong download availability");
        }
    }

    private static void transfer(long handle, File source, File destination, long expectedBytes, byte[] expectedSha256,
            BooleanSupplier authorized) throws IOException {
        Objects.requireNonNull(source, "source");
        Objects.requireNonNull(destination, "destination");
        Objects.requireNonNull(expectedSha256, "expectedSha256");
        Objects.requireNonNull(authorized, "authorized");
        if (expectedBytes < 0) {
            throw new IllegalArgumentException("negative expected size " + expectedBytes);
        }
        if (expectedSha256.length != SHA256_BYTES) {
            throw new IllegalArgumentException("expected SHA-256 holds " + expectedSha256.length
                    + " bytes, expected " + SHA256_BYTES);
        }
        if (!source.isFile()) {
            throw new IOException("source is not a regular file: " + source);
        }
        File parent = destination.getAbsoluteFile().getParentFile();
        if (parent == null || !parent.isDirectory()) {
            throw new IOException("destination has no existing directory: " + destination);
        }
        if (destination.exists()) {
            throw new IOException("destination already exists: " + destination);
        }
        if (!authorized.getAsBoolean()) {
            throw new IOException("publication of " + destination.getName() + " revoked before copy");
        }
        File temporary = File.createTempFile(temporaryPrefix(destination.getName()), ".tmp", parent);
        try {
            long copied = copy(source, temporary, expectedBytes, authorized);
            if (copied != expectedBytes) {
                throw new IOException("copied " + copied + " bytes of " + source.getName()
                        + ", expected " + expectedBytes);
            }
            if (temporary.length() != expectedBytes) {
                throw new IOException("temporary copy of " + destination.getName() + " holds "
                        + temporary.length() + " bytes, expected " + expectedBytes);
            }
            if (!complete(handle, copied)) throw new AssertionError("Premature download availability");
            if (!MessageDigest.isEqual(digestFile(temporary, expectedBytes), expectedSha256)) {
                throw new IOException("SHA-256 mismatch on the copy of " + source.getName());
            }
            if (!authorized.getAsBoolean()) throw new IOException("revoked before publication");
            int error = publishExclusive(temporary.getAbsolutePath().getBytes(StandardCharsets.UTF_8),
                    destination.getAbsolutePath().getBytes(StandardCharsets.UTF_8));
            if (error != 0) throw new IOException("exclusive rename failed, errno " + error);
        } catch (IOException | RuntimeException | AssertionError failure) {
            try {
                Files.deleteIfExists(temporary.toPath());
            } catch (IOException cleanup) {
                failure.addSuppressed(cleanup);
            }
            throw failure;
        }
    }

    /**
     * Runs the deterministic self tests in {@code dir}, which must exist, be a
     * directory and be empty. Leaves the directory empty, including after a
     * failure.
     */
    static void run(File dir) throws Exception {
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
        try {
            success(dir);
            mismatch(dir);
            revocation(dir);
            collision(dir);
            publicationBoundary(dir);
        } finally {
            deleteContents(dir);
        }
        System.out.println("PASS offline copy: exact size and SHA-256 verified before publication,"
                + " mismatch, partial copy, revocation and existing destination refused");
    }

    private static long copy(File source, File temporary, long expectedBytes,
            BooleanSupplier authorized) throws IOException {
        long total = 0;
        try (InputStream in = new BufferedInputStream(new FileInputStream(source));
                FileOutputStream out = new FileOutputStream(temporary)) {
            byte[] chunk = new byte[CHUNK_BYTES];
            for (int n; (n = in.read(chunk)) >= 0; ) {
                if (n == 0) {
                    continue;
                }
                if (!authorized.getAsBoolean()) {
                    throw new IOException("publication revoked while copying " + source.getName());
                }
                if (n > expectedBytes - total) {
                    throw new IOException("source " + source.getName() + " exceeds the expected "
                            + expectedBytes + " bytes");
                }
                out.write(chunk, 0, n);
                total += n;
            }
            out.getFD().sync();
        }
        return total;
    }

    private static MessageDigest newSha256() throws IOException {
        try {
            return MessageDigest.getInstance("SHA-256");
        } catch (NoSuchAlgorithmException missing) {
            throw new IOException("SHA-256 is unavailable", missing);
        }
    }

    /** {@link File#createTempFile} requires a prefix of at least three
     *  characters. */
    private static String temporaryPrefix(String name) {
        return name.length() >= 3 ? name + "." : "copy-";
    }

    private static void success(File dir) throws Exception {
        try {
            File source = new File(dir, "success-source.bin");
            File destination = new File(dir, "success-destination.bin");
            byte[] data = fixture(FIXTURE_BYTES, FIXTURE_SEED);
            Files.write(source.toPath(), data);
            publish(1, source, destination, data.length, sha256(data), () -> true);
            require(destination.isFile(), "published destination is missing");
            require(destination.length() == data.length, "published size is " + destination.length()
                    + ", expected " + data.length);
            require(Arrays.equals(readAll(destination), data),
                    "published bytes differ from the source");
            require(Arrays.equals(readAll(source), data), "source changed during publication");
            expectFiles(dir, "success-destination.bin", "success-source.bin");

            // An empty source publishes an empty destination with the empty digest.
            File emptySource = new File(dir, "empty-source.bin");
            File emptyDestination = new File(dir, "empty-destination.bin");
            byte[] empty = new byte[0];
            Files.write(emptySource.toPath(), empty);
            publish(1, emptySource, emptyDestination, 0, sha256(empty), () -> true);
            require(emptyDestination.isFile() && emptyDestination.length() == 0,
                    "empty publication did not produce an empty destination");
            expectFiles(dir, "empty-destination.bin", "empty-source.bin",
                    "success-destination.bin", "success-source.bin");
        } finally {
            deleteContents(dir);
        }
    }

    private static void mismatch(File dir) throws Exception {
        try {
            File source = new File(dir, "mismatch-source.bin");
            File destination = new File(dir, "mismatch-destination.bin");
            byte[] data = fixture(FIXTURE_BYTES, FIXTURE_SEED);
            Files.write(source.toPath(), data);

            // An expectation smaller than the source stops the copy at the bound.
            expectRefusal(source, destination, 1000, sha256(data), () -> true,
                    "an undersized expectation");
            require(!destination.exists(), "undersized expectation published the destination");
            expectFiles(dir, "mismatch-source.bin");

            // A source shorter than the expectation is a partial copy.
            Files.write(source.toPath(), fixture(1000, FIXTURE_SEED));
            expectRefusal(source, destination, data.length, sha256(data), () -> true,
                    "a partial copy");
            require(!destination.exists(), "partial copy published the destination");
            expectFiles(dir, "mismatch-source.bin");

            // The right size with a wrong digest is refused after the copy.
            Files.write(source.toPath(), data);
            byte[] wrong = sha256(data);
            wrong[0] ^= (byte) 0xFF;
            expectRefusal(source, destination, data.length, wrong, () -> true, "a digest mismatch");
            require(!destination.exists(), "digest mismatch published the destination");
            expectFiles(dir, "mismatch-source.bin");
            require(Arrays.equals(readAll(source), data), "source changed during refused copies");
        } finally {
            deleteContents(dir);
        }
    }

    private static void revocation(File dir) throws Exception {
        try {
            File source = new File(dir, "revocation-source.bin");
            File destination = new File(dir, "revocation-destination.bin");
            byte[] data = fixture(FIXTURE_BYTES, FIXTURE_SEED);
            Files.write(source.toPath(), data);

            // Revoked before the first byte: no temporary file is ever created.
            AtomicInteger earlyCalls = new AtomicInteger();
            expectRefusal(source, destination, data.length, sha256(data),
                    () -> {
                        earlyCalls.incrementAndGet();
                        return false;
                    },
                    "a publication revoked before the copy");
            require(earlyCalls.get() == 1, "pre-copy revocation consulted the authorization "
                    + earlyCalls.get() + " times, expected 1");
            require(!destination.exists(), "revoked publication created the destination");
            expectFiles(dir, "revocation-source.bin");

            // Revoked from the second chunk on: the copy stops mid-way and the
            // temporary sibling is removed. The pre-check and the first chunk
            // pass, the second chunk check refuses.
            AtomicInteger midCalls = new AtomicInteger();
            expectRefusal(source, destination, data.length, sha256(data),
                    () -> midCalls.incrementAndGet() <= 2, "a publication revoked mid-copy");
            require(midCalls.get() == 3, "mid-copy revocation stopped after " + midCalls.get()
                    + " authorization checks, expected 3");
            require(!destination.exists(), "revoked copy published the destination");
            expectFiles(dir, "revocation-source.bin");
            require(Arrays.equals(readAll(source), data), "source changed during revoked copies");
        } finally {
            deleteContents(dir);
        }
    }

    private static void publicationBoundary(File dir) throws Exception {
        File source = new File(dir, "empty.bin");
        File target = new File(dir, "winner.bin");
        byte[] empty = new byte[0];
        Files.write(source.toPath(), empty);
        AtomicInteger checks = new AtomicInteger();
        expectRefusal(source, target, 0, sha256(empty), () -> checks.incrementAndGet() == 1,
                "revocation after verification");
        require(checks.get() == 2, "missing final grant check");
        expectFiles(dir, "empty.bin");

        checks.set(0);
        byte[] winner = {1, 2, 3};
        expectRefusal(source, target, 0, sha256(empty), () -> {
            if (checks.incrementAndGet() == 2) {
                try {
                    Files.write(target.toPath(), winner, java.nio.file.StandardOpenOption.CREATE_NEW);
                } catch (IOException error) {
                    throw new AssertionError(error);
                }
            }
            return true;
        }, "concurrent publication");
        require(Arrays.equals(readAll(target), winner), "concurrent winner overwritten");
        expectFiles(dir, "empty.bin", "winner.bin");
    }

    private static void collision(File dir) throws Exception {
        try {
            // The destination already holds a file, named like the checkpoint
            // databases of the Check scenario; the publication must refuse
            // without overwriting it.
            File source = new File(dir, "collision-source.bin");
            File destination = new File(dir, "resume-1.db");
            byte[] data = fixture(FIXTURE_BYTES, FIXTURE_SEED);
            byte[] existing = fixture(4096, 0x85EBCA6B);
            Files.write(source.toPath(), data);
            Files.write(destination.toPath(), existing);
            expectRefusal(source, destination, data.length, sha256(data), () -> true,
                    "a publication onto an existing destination");
            require(Arrays.equals(readAll(destination), existing),
                    "the existing destination was overwritten");
            require(Arrays.equals(readAll(source), data), "source changed during the refused copy");
            expectFiles(dir, "collision-source.bin", "resume-1.db");
        } finally {
            deleteContents(dir);
        }
    }

    private static void expectRefusal(File source, File destination, long expectedBytes,
            byte[] expectedSha256, BooleanSupplier authorized, String what) throws Exception {
        try {
            publish(1, source, destination, expectedBytes, expectedSha256, authorized);
        } catch (IOException refused) {
            return;
        }
        throw new Exception(what + " was not refused");
    }

    private static void require(boolean condition, String message) throws Exception {
        if (!condition) {
            throw new Exception(message);
        }
    }

    private static byte[] readAll(File file) throws Exception {
        return Files.readAllBytes(file.toPath());
    }

    private static byte[] sha256(byte[] data) throws Exception {
        return MessageDigest.getInstance("SHA-256").digest(data);
    }

    /** Deterministic well-mixed bytes from a xorshift32 sequence: pure integer
     *  math, identical on every runtime. */
    private static byte[] fixture(int size, int seed) {
        byte[] data = new byte[size];
        int state = seed;
        for (int i = 0; i < size; i++) {
            state ^= state << 13;
            state ^= state >>> 17;
            state ^= state << 5;
            data[i] = (byte) state;
        }
        return data;
    }

    private static void expectFiles(File dir, String... expected) throws Exception {
        String[] actual = dir.list();
        if (actual == null) {
            throw new Exception("cannot list " + dir);
        }
        Arrays.sort(actual);
        Arrays.sort(expected);
        require(Arrays.equals(actual, expected), "directory holds " + Arrays.toString(actual)
                + ", expected " + Arrays.toString(expected));
    }

    private static void deleteContents(File dir) throws Exception {
        String[] names = dir.list();
        if (names == null) {
            throw new Exception("cannot list " + dir);
        }
        for (String name : names) {
            File file = new File(dir, name);
            require(file.isFile() && file.delete(), "cannot delete " + file);
        }
    }
}
