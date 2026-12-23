package org.vehicoule.providercheck;

import android.app.Activity;
import android.os.Process;
import java.util.Arrays;
import android.os.Bundle;
import android.view.Gravity;
import android.widget.TextView;

public final class Check extends Activity {
    private static native int runCheck();

    private static native long peakRss();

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
                result = code == 0 ? "PASS · Blood + Wasm\n\nLRCLIB lyrics\nYTM search and resolution\n\nOffline fixtures · PID " + Process.myPid()
                        + "\nLibrary load " + (loaded - start) / 1000 + " µs"
                        + "\nFirst run " + first / 1000 + " µs"
                        + "\nMedian of five " + repeats[2] / 1000 + " µs"
                        + "\nPeak RSS " + peakRss() + " KiB"
                        : "FAIL · provider check " + code;
            } catch (LinkageError error) {
                result = "FAIL · " + error;
            }
            String message = result;
            runOnUiThread(() -> status.setText(message));
        }, "provider-check").start();
    }
}
