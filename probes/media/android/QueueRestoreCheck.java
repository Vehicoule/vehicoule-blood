package org.vehicoule.mediacheck;

import java.io.File;
import java.io.IOException;
import java.nio.charset.StandardCharsets;
import java.nio.file.Files;
import java.util.Arrays;

/**
 * Verifies Blood queue restore with duplicate occurrences and stale platform
 * command replay across three host sessions over a real SQLite v5 checkpoint:
 * the restored queue keeps every occurrence, the selected occurrence is the
 * second duplicate, every Session 1 command and AudioFocus callback tagged
 * with the old load is rejected, and a fresh Session 2 removal of only the
 * first duplicate resumes the selected occurrence at its saved position in
 * Session 3. The whole scenario runs inside one native call; the step code
 * identifies the first failed assertion.
 */
public final class QueueRestoreCheck {
    private static final byte[] SQLITE_MAGIC = "SQLite format 3\0".getBytes(StandardCharsets.UTF_8);

    private QueueRestoreCheck() {}

    private static native long queueRestoreCheck(byte[] path);

    public static void run(File dir) throws Exception {
        if (dir == null || !dir.isDirectory()) {
            throw new IllegalArgumentException("missing probe dir");
        }
        File db = new File(dir, "queue-restore.db");
        byte[] path = db.getAbsolutePath().getBytes(StandardCharsets.UTF_8);
        long code = queueRestoreCheck(path);
        if (code != 0) {
            throw new AssertionError("vc_queue_restore_check failed at step " + code);
        }
        verifyCheckpoint(db);
    }

    static void verifyCheckpoint(File db) throws IOException {
        if (!db.exists() || db.length() == 0) {
            throw new AssertionError("checkpoint file missing or empty: " + db);
        }
        byte[] head = new byte[SQLITE_MAGIC.length];
        try (java.io.InputStream in = Files.newInputStream(db.toPath())) {
            int read = in.read(head);
            if (read != head.length || !Arrays.equals(head, SQLITE_MAGIC)) {
                throw new AssertionError("not a SQLite v5 checkpoint: " + db);
            }
        }
    }
}
