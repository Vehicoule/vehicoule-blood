package org.vehicoule.mediacheck;

import java.io.File;
import java.io.IOException;
import java.io.InputStream;
import java.nio.charset.StandardCharsets;
import java.nio.file.Files;
import java.util.Arrays;

/**
 * Verifies Blood album browse refresh with repeated occurrences and credits
 * across three host sessions over a real SQLite v5 checkpoint. Session 1
 * builds a two-disc album (Album 700) whose Disc 2 track 1 repeats
 * Recording 42 from Disc 1 track 1, saves and favorites Recording 42, plays
 * it to 850 ms and persists. Session 2 restores, refreshes the album credits
 * (adding Artist Gamma) and adds a bonus track (Recording 44 on Disc 2
 * track 2) while keeping both repeated occurrences of Recording 42, then
 * persists again. Session 3 cold-restarts and asserts every refreshed fact
 * survived: updated credits, both discs, all 4 track occurrences, the bonus
 * track, saved/favorite state and the 850 ms resume point. The whole scenario
 * runs inside one native call; the step code identifies the first failed
 * assertion.
 */
public final class AlbumRefreshCheck {
    private static final byte[] SQLITE_MAGIC = "SQLite format 3\0".getBytes(StandardCharsets.UTF_8);

    private AlbumRefreshCheck() {}

    private static native long albumRefreshCheck(byte[] path);

    public static void run(File dir) throws Exception {
        if (dir == null || !dir.isDirectory()) {
            throw new IllegalArgumentException("missing probe dir");
        }
        File db = new File(dir, "album-refresh.db");
        byte[] path = db.getAbsolutePath().getBytes(StandardCharsets.UTF_8);
        long code = albumRefreshCheck(path);
        if (code != 0) {
            throw new AssertionError("vc_album_refresh_check failed at step " + code);
        }
        verifyCheckpoint(db);
    }

    static void verifyCheckpoint(File db) throws IOException {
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
