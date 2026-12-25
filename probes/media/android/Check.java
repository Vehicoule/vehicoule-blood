package org.vehicoule.mediacheck;

import android.app.Activity;
import android.os.Bundle;
import android.view.Gravity;
import android.widget.TextView;
import java.io.File;
import java.io.IOException;
import java.nio.file.Files;

public final class Check extends Activity {
    private static native long restore(byte[] path, int kind, long value);

    interface Decoder {
        int seek(int targetMs) throws Exception;
    }

    private static native boolean decodeSeek(byte[] path, int kind, int targetMs, Decoder decoder)
            throws Exception;

    static void seek(File dir, int kind, int targetMs, Decoder decoder) throws Exception {
        File db = new File(dir, "resume-" + kind + ".db");
        byte[] path = db.getAbsolutePath().getBytes(java.nio.charset.StandardCharsets.UTF_8);
        if (!decodeSeek(path, kind, targetMs, decoder)) throw new AssertionError("Seek failed " + kind);
    }

    private static void interruption(File dir) throws Exception {
        IOException interrupted = new IOException("decoder interrupted");
        try {
            seek(dir, 1, 900, target -> { throw interrupted; });
            throw new AssertionError("Missing decoder exception");
        } catch (IOException error) {
            if (error != interrupted) throw error;
        }
        if (new File(dir, "resume-1.db").exists()) throw new AssertionError("Unconfirmed seek saved");
        seek(dir, 1, 900, target -> target - 3);
        if (resume(dir, 1) != 897) throw new AssertionError("Saved target instead of actual");
    }

    static int checkpoint(File dir, int kind, int value) {
        File db = new File(dir, "resume-" + kind + ".db");
        byte[] path = db.getAbsolutePath().getBytes(java.nio.charset.StandardCharsets.UTF_8);
        long restored = restore(path, kind, value);
        if (restored <= 0 || restored > Integer.MAX_VALUE || (value != 0 && restored != value)) throw new AssertionError("Checkpoint mismatch " + kind);
        return (int) restored;
    }

    static int resume(File dir, int kind) {
        return checkpoint(dir, kind, 0);
    }

    private interface Scenario {
        void run(File directory) throws Exception;
    }

    private String check(String name, Scenario scenario) {
        try {
            File dir = Files.createTempDirectory(getCacheDir().toPath(), "media").toFile();
            try {
                scenario.run(dir);
            } finally {
                File[] files = dir.listFiles();
                if (files == null) throw new IOException("Cannot list test files");
                for (File file : files) Files.delete(file.toPath());
                Files.delete(dir.toPath());
            }
            return "PASS · " + name;
        } catch (Exception | AssertionError error) {
            android.util.Log.e("MediaCheck", name, error);
            return "FAIL · " + name + "\n" + error;
        }
    }

    @Override public void onCreate(Bundle state) {
        super.onCreate(state);
        TextView status = new TextView(this);
        status.setGravity(Gravity.CENTER);
        status.setTextSize(18);
        status.setText("Checking offline copies…");
        setContentView(status);
        new Thread(() -> {
            System.loadLibrary("mediacheck");
            String result = check("Verified offline copies", OfflineCopy::run)
                    + "\n" + check("Interrupted seek", Check::interruption)
                    + "\n" + check("UTF-8 passage and PDF", BookCheck::run)
                    + "\n" + check("Stereo PCM at 800 ms", AudioCheck::run)
                    + "\n" + check("Video at 1000 ms", VideoCheck::run)
                    + "\n" + check("Audio focus and delayed seek", dir -> FocusAudioCheck.run(this, dir))
                    + "\n" + check("Permission revoke and relink", LocalFileRelinkCheck::run)
                    + "\n" + check("Read while listening", ReadWhileListeningCheck::run)
                    + "\n" + check("Queue after restore", QueueRestoreCheck::run)
                    + "\n" + check("Video tracks and alternate cuts", VideoTracksCheck::run)
                    + "\n" + check("HTTP download fallback", DownloadFallbackCheck::run)
                    + "\n" + check("Decoder cancellation deadline", DecoderDeadlineCheck::run)
                    + "\n" + check("Queue MediaSession skip", dir -> QueueMediaSessionCheck.run(this, dir))
                    + "\n" + check("Album refresh with repeated occurrences", AlbumRefreshCheck::run)
                    + "\n" + check("SAF URI grant revoke and relink", dir -> SafUriGrantCheck.run(this, dir))
                    + "\n" + check("Chapter, episode & focus interruption", ChapterEpisodeCheck::run);
            android.util.Log.i("MediaCheck", "Result:\n" + result);
            runOnUiThread(() -> status.setText(result));
        }, "media-check").start();
    }
}
