package org.vehicoule.mediacheck;

import java.io.File;
import java.io.IOException;
import java.io.InputStream;
import java.nio.charset.StandardCharsets;
import java.nio.file.Files;
import java.util.Arrays;

/**
 * Check 16: Verifies Blood book chapter/layout navigation, video
 * season/episode/alternate cut isolation, natural-end resume clearing, and
 * cross-surface music-to-video audio focus handoff across a real SQLite v5
 * cold restart. The whole scenario runs inside one native call; the step code
 * identifies the first failed assertion.
 */
public final class ChapterEpisodeCheck {
    private static final byte[] SQLITE_MAGIC = "SQLite format 3\0".getBytes(StandardCharsets.UTF_8);

    private ChapterEpisodeCheck() {}

    private static native long chapterEpisodeCheck(byte[] path);

    public static void run(File dir) throws Exception {
        if (dir == null || !dir.isDirectory()) {
            throw new IllegalArgumentException("Check 16: missing probe dir");
        }
        File db = new File(dir, "chapter-episode.db");
        byte[] path = db.getAbsolutePath().getBytes(StandardCharsets.UTF_8);
        long code = chapterEpisodeCheck(path);
        if (code != 0) {
            throw new AssertionError("Check 16: vc_chapter_episode_check failed at step " + code);
        }
        verifyCheckpoint(db);
    }

    static void verifyCheckpoint(File db) throws IOException {
        if (!db.exists() || db.length() == 0) {
            throw new AssertionError("Check 16: checkpoint file missing or empty: " + db);
        }
        byte[] head = new byte[SQLITE_MAGIC.length];
        try (InputStream in = Files.newInputStream(db.toPath())) {
            int read = in.read(head);
            if (read != head.length || !Arrays.equals(head, SQLITE_MAGIC)) {
                throw new AssertionError("Check 16: not a SQLite v5 checkpoint: " + db);
            }
        }
    }
}
