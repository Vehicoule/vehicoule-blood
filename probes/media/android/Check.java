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
            String result = check("UTF-8 passage and PDF", BookCheck::run)
                    + "\n" + check("Stereo PCM at 800 ms", AudioCheck::run)
                    + "\n" + check("Video at 1000 ms", VideoCheck::run);
            runOnUiThread(() -> status.setText(result));
        }, "media-check").start();
    }
}
