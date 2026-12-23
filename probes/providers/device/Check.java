package org.vehicoule.providercheck;

import android.app.Activity;
import android.os.Bundle;
import android.os.Process;
import android.view.Gravity;
import android.widget.TextView;
import java.io.File;
import java.io.FileInputStream;
import java.io.FileOutputStream;
import java.io.IOException;
import java.nio.charset.StandardCharsets;
import java.util.Arrays;

public final class Check extends Activity {
    private static native int runCheck();

    private static native int runTrustCheck(byte[] dir, int mode);

    private static native long peakRss();

    private static boolean hasTrustState(File dir) {
        File[] files = dir.listFiles();
        if (files == null) return false;
        for (File file : files) {
            if (file.isFile() && file.getName().endsWith(".trust.json")) return true;
        }
        return false;
    }

    private static void deleteTree(File file) {
        if (!file.exists()) return;
        File[] children = file.listFiles();
        if (children != null) {
            for (File child : children) deleteTree(child);
        }
        file.delete();
    }

    private static void copyFile(File src, File dst) throws IOException {
        try (FileInputStream in = new FileInputStream(src);
             FileOutputStream out = new FileOutputStream(dst)) {
            byte[] buf = new byte[8192];
            int n;
            while ((n = in.read(buf)) > 0) out.write(buf, 0, n);
        }
    }

    private static void writeText(File dst, String content) throws IOException {
        try (FileOutputStream out = new FileOutputStream(dst)) {
            out.write(content.getBytes(StandardCharsets.UTF_8));
        }
    }

    private static byte[] utf8Path(File dir) {
        return dir.getAbsolutePath().getBytes(StandardCharsets.UTF_8);
    }

    private String verifyPersistedTrust() throws IOException {
        File trustDir = new File(getFilesDir(), "provider-trust");
        if (!hasTrustState(trustDir)) {
            int code = runTrustCheck(utf8Path(trustDir), 3);
            if (code != 0) return "FAIL · trust install " + code;
            if (!hasTrustState(trustDir)) return "FAIL · trust state missing after install";
            return "Persisted trust: installed (launch 1)";
        }

        int restored = runTrustCheck(utf8Path(trustDir), 4);
        if (restored != 0) return "FAIL · trust restore " + restored;

        File missingDir = new File(getCacheDir(), "trust-missing");
        File corruptDir = new File(getCacheDir(), "trust-corrupt");
        File tamperedDir = new File(getCacheDir(), "trust-tampered");
        try {
            deleteTree(missingDir);
            deleteTree(corruptDir);
            deleteTree(tamperedDir);
            if (!missingDir.mkdirs() || !corruptDir.mkdirs() || !tamperedDir.mkdirs()) {
                return "FAIL · could not create refusal scratch dirs";
            }
            File[] files = trustDir.listFiles();
            if (files == null) return "FAIL · unreadable trust dir";
            for (File file : files) {
                if (!file.isFile()) continue;
                String name = file.getName();
                if (name.endsWith(".installed.json")) {
                    copyFile(file, new File(missingDir, name));
                    copyFile(file, new File(corruptDir, name));
                    copyFile(file, new File(tamperedDir, name));
                } else if (name.endsWith(".trust.json")) {
                    writeText(new File(corruptDir, name), "{ invalid trust state");
                    copyFile(file, new File(tamperedDir, name));
                }
            }
            writeText(
                    new File(tamperedDir, "org.vehicoule.lrclib.installed.json"),
                    "{\"version\":\"0.3.0\",\"sha256\":\"0000000000000000000000000000000000000000000000000000000000000000\"}");
            writeText(
                    new File(tamperedDir, "org.vehicoule.ytm.installed.json"),
                    "{\"version\":\"0.4.1\",\"sha256\":\"0000000000000000000000000000000000000000000000000000000000000000\"}");

            int missing = runTrustCheck(utf8Path(missingDir), 5);
            if (missing != 0) return "FAIL · missing trust refusal " + missing;
            int corrupt = runTrustCheck(utf8Path(corruptDir), 5);
            if (corrupt != 0) return "FAIL · corrupt trust refusal " + corrupt;
            int tampered = runTrustCheck(utf8Path(tamperedDir), 6);
            if (tampered != 0) return "FAIL · tampered trust refusal " + tampered;
            return "Persisted trust: restored offline + 3 refusals OK";
        } finally {
            deleteTree(missingDir);
            deleteTree(corruptDir);
            deleteTree(tamperedDir);
        }
    }

    @Override public void onCreate(Bundle state) {
        super.onCreate(state);
        TextView status = new TextView(this);
        status.setGravity(Gravity.CENTER);
        status.setTextSize(19);
        status.setText("Verifying signed providers…");
        setContentView(status);
        new Thread(() -> {
            String result;
            try {
                long start = System.nanoTime();
                System.loadLibrary("providercheck");
                long loaded = System.nanoTime();
                int code = runCheck();
                long first = System.nanoTime() - loaded;
                long[] repeats = new long[5];
                for (int i = 0; i < repeats.length && code == 0; i++) {
                    long before = System.nanoTime();
                    code = runCheck();
                    repeats[i] = System.nanoTime() - before;
                }
                Arrays.sort(repeats);
                if (code != 0) {
                    result = "FAIL · provider check " + code;
                } else {
                    String trustLine = verifyPersistedTrust();
                    if (trustLine.startsWith("FAIL")) {
                        result = trustLine;
                    } else {
                        result = "PASS · Blood + Wasm\n\nLRCLIB lyrics\nYTM search and resolution\n"
                                + trustLine
                                + "\n\nOffline fixtures · PID " + Process.myPid()
                                + "\nLibrary load " + (loaded - start) / 1000 + " µs"
                                + "\nFirst run " + first / 1000 + " µs"
                                + "\nMedian of five " + repeats[2] / 1000 + " µs"
                                + "\nPeak RSS " + peakRss() + " KiB";
                    }
                }
            } catch (LinkageError | IOException error) {
                result = "FAIL · " + error;
            }
            String message = result;
            runOnUiThread(() -> status.setText(message));
        }, "provider-check").start();
    }
}
