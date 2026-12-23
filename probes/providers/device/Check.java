package org.vehicoule.providercheck;

import android.app.Activity;
import android.os.Bundle;
import android.view.Gravity;
import android.widget.TextView;

public final class Check extends Activity {
    private static native int runCheck();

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
                System.loadLibrary("providercheck");
                int code = runCheck();
                result = code == 0 ? "PASS · Blood + Wasm\n\nLRCLIB lyrics\nYTM search and resolution\n\nOffline fixtures"
                                   : "FAIL · provider check " + code;
            } catch (LinkageError error) {
                result = "FAIL · " + error;
            }
            String message = result;
            runOnUiThread(() -> status.setText(message));
        }, "provider-check").start();
    }
}
