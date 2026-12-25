package org.vehicoule.storagecheck;

import android.app.Activity;
import android.os.Bundle;
import android.os.Process;
import android.util.Log;
import android.view.Gravity;
import android.widget.TextView;
import java.io.File;
import java.nio.charset.StandardCharsets;
import java.util.Arrays;
import java.util.Locale;

public final class Check extends Activity {
    private static final String TAG = "VehicouleStorage";
    private static final int RUNS = 5;

    private static native int runStep(byte[] path, int step);

    private static native int runMigrationCheck(byte[] dir);

    private static native int runSyncCheck(byte[] dir);

    private static native int runCrashCheck(byte[] dir);

    private static native long peakRss();

    private static byte[] utf8Path(File file) {
        return file.getAbsolutePath().getBytes(StandardCharsets.UTF_8);
    }

    private static void deleteDb(File db) {
        db.delete();
        new File(db.getAbsolutePath() + "-wal").delete();
        new File(db.getAbsolutePath() + "-shm").delete();
        new File(db.getAbsolutePath() + "-journal").delete();
    }

    private static void deleteRecursively(File file) {
        File[] children = file.listFiles();
        if (children != null) {
            for (File child : children) deleteRecursively(child);
        }
        file.delete();
    }

    /** Runs the v1/v4 -> v5 migration and corruption refusal suite in a fresh
     *  temp dir under getFilesDir() and removes every migration DB afterwards. */
    private String runMigrationSuite() {
        File dir = new File(getFilesDir(), "migration-check");
        deleteRecursively(dir);
        try {
            if (!dir.mkdirs() && !dir.isDirectory()) {
                throw new IllegalStateException("migration dir");
            }
            int rc = runMigrationCheck(utf8Path(dir));
            if (rc != 0) throw new IllegalStateException("migration check rc=" + rc);
            String line = "PASS · Android v1/v4->v5 migration and corruption refusal";
            Log.i(TAG, line);
            return line;
        } finally {
            deleteRecursively(dir);
        }
    }

    /** Runs the two-client offline sync persistence, restart and conflict
     *  suite in a fresh temp dir under getFilesDir() and removes both device
     *  databases afterwards. */
    private String runSyncSuite() {
        File dir = new File(getFilesDir(), "sync-check");
        deleteRecursively(dir);
        try {
            if (!dir.mkdirs() && !dir.isDirectory()) {
                throw new IllegalStateException("sync dir");
            }
            int rc = runSyncCheck(utf8Path(dir));
            if (rc != 0) throw new IllegalStateException("sync check rc=" + rc);
            String line = "PASS · Android two-client offline sync & history-clear restart";
            Log.i(TAG, line);
            return line;
        } finally {
            deleteRecursively(dir);
        }
    }

    /** Runs the SQLite crash-interruption & uncommitted-commit recovery suite
     *  (rollback, torn WAL frame, staging artifact, torn page refusal and
     *  post-recovery restart) in a fresh temp dir under getFilesDir() and
     *  removes every crash database afterwards. */
    private String runCrashSuite() {
        File dir = new File(getFilesDir(), "crash-check");
        deleteRecursively(dir);
        try {
            if (!dir.mkdirs() && !dir.isDirectory()) {
                throw new IllegalStateException("crash dir");
            }
            int rc = runCrashCheck(utf8Path(dir));
            if (rc != 0) throw new IllegalStateException("crash check rc=" + rc);
            String line = "PASS · Android SQLite crash-interruption & WAL recovery";
            Log.i(TAG, line);
            return line;
        } finally {
            deleteRecursively(dir);
        }
    }

    private static String fmtMs(long nanos) {
        return String.format(Locale.US, "%.3f", nanos / 1_000_000.0);
    }

    private static String summaryLine(String label, long[] samples) {
        long[] sorted = samples.clone();
        Arrays.sort(sorted);
        return label + " " + fmtMs(sorted[sorted.length / 2]) + " ms ("
                + fmtMs(sorted[0]) + "–" + fmtMs(sorted[sorted.length - 1]) + ")";
    }

    @Override public void onCreate(Bundle state) {
        super.onCreate(state);
        TextView status = new TextView(this);
        status.setGravity(Gravity.CENTER);
        status.setTextSize(17);
        status.setText("Running storage migration and dense v5 benchmark…");
        setContentView(status);
        new Thread(() -> {
            String result;
            try {
                long start = System.nanoTime();
                System.loadLibrary("storagecheck");
                long loaded = System.nanoTime();

                String migrationLine = runMigrationSuite();
                String syncLine = runSyncSuite();
                String crashLine = runCrashSuite();

                File persisted = new File(getFilesDir(), "persisted-dense-v5.db");
                byte[] persistedPath = utf8Path(persisted);
                String restartLine;
                if (!persisted.exists()) {
                    int rc = runStep(persistedPath, 1);
                    if (rc != 0) throw new IllegalStateException("persisted save " + rc);
                    rc = runStep(persistedPath, 5);
                    if (rc != 0) throw new IllegalStateException("persisted schema " + rc);
                    restartLine = "Cross-launch v5: saved (" + persisted.length() + " B)";
                } else {
                    long t0 = System.nanoTime();
                    int rc = runStep(persistedPath, 2);
                    long tReopen = System.nanoTime() - t0;
                    if (rc != 0) throw new IllegalStateException("persisted reopen " + rc);
                    long t1 = System.nanoTime();
                    rc = runStep(persistedPath, 3);
                    long tMutate = System.nanoTime() - t1;
                    if (rc != 0) throw new IllegalStateException("persisted mutate " + rc);
                    rc = runStep(persistedPath, 4);
                    if (rc != 0) throw new IllegalStateException("persisted verify " + rc);
                    rc = runStep(persistedPath, 5);
                    if (rc != 0) throw new IllegalStateException("persisted schema " + rc);
                    // Reset for the next launch so repeated relaunches stay deterministic.
                    deleteDb(persisted);
                    rc = runStep(persistedPath, 1);
                    if (rc != 0) throw new IllegalStateException("persisted reset " + rc);
                    restartLine = "Cross-launch v5: reopen " + fmtMs(tReopen)
                            + " ms · mutate " + fmtMs(tMutate) + " ms";
                }

                long[] saveNs = new long[RUNS];
                long[] reopenNs = new long[RUNS];
                long[] mutateNs = new long[RUNS];
                long[] verifyNs = new long[RUNS];
                long dbBytes = 0;

                for (int i = 0; i < RUNS; i++) {
                    File db = new File(getCacheDir(), "dense-v5-run-" + i + ".db");
                    deleteDb(db);
                    byte[] path = utf8Path(db);
                    try {
                        long t = System.nanoTime();
                        int rc = runStep(path, 1);
                        saveNs[i] = System.nanoTime() - t;
                        if (rc != 0) throw new IllegalStateException("run " + i + " save " + rc);
                        if (runStep(path, 5) != 0) throw new IllegalStateException("run " + i + " schema");
                        dbBytes = db.length();

                        t = System.nanoTime();
                        rc = runStep(path, 2);
                        reopenNs[i] = System.nanoTime() - t;
                        if (rc != 0) throw new IllegalStateException("run " + i + " reopen " + rc);

                        t = System.nanoTime();
                        rc = runStep(path, 3);
                        mutateNs[i] = System.nanoTime() - t;
                        if (rc != 0) throw new IllegalStateException("run " + i + " mutate " + rc);

                        t = System.nanoTime();
                        rc = runStep(path, 4);
                        verifyNs[i] = System.nanoTime() - t;
                        if (rc != 0) throw new IllegalStateException("run " + i + " verify " + rc);
                    } finally {
                        deleteDb(db);
                    }
                }

                long rss = peakRss();
                result = migrationLine + "\n"
                        + syncLine + "\n"
                        + crashLine + "\n\n"
                        + "PASS · Dense v5 SQLite (" + RUNS + " runs)\n\n"
                        + "10,000 items · 2,500 tracks · 10,000 bindings\n"
                        + restartLine + "\n\n"
                        + summaryLine("Save", saveNs) + "\n"
                        + summaryLine("Reopen", reopenNs) + "\n"
                        + summaryLine("Mutate", mutateNs) + "\n"
                        + summaryLine("Verify", verifyNs) + "\n\n"
                        + "DB " + dbBytes + " B · PID " + Process.myPid() + "\n"
                        + "JNI load " + (loaded - start) / 1000 + " µs · Peak RSS " + rss + " KiB";
                Log.i(TAG, result.replace('\n', ' '));
            } catch (LinkageError | RuntimeException error) {
                result = "FAIL · " + error;
                Log.e(TAG, result, error);
            }
            String message = result;
            runOnUiThread(() -> status.setText(message));
        }, "storage-check").start();
    }
}
