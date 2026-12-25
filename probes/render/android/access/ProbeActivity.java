package org.vehicoule.rendercheck;

import android.app.NativeActivity;
import android.graphics.Color;
import android.os.Bundle;
import android.view.MotionEvent;
import android.view.View;
import android.view.ViewGroup;
import android.view.accessibility.AccessibilityNodeInfo;
import android.widget.FrameLayout;
import java.nio.ByteBuffer;
import java.nio.ByteOrder;
import java.nio.charset.StandardCharsets;
import java.util.Arrays;
import java.util.HashMap;
import java.util.HashSet;
import java.util.Iterator;
import java.util.Set;
import java.util.Map;

/**
 * Debug-only accessibility overlay for the render probe. Blood draws every pixel and
 * owns all touch input; this layer only mirrors the semantic tree as transparent,
 * accessibility-clickable views so TalkBack can traverse and activate controls.
 *
 * The native host registers {@link #press(long, long)} via RegisterNatives and calls
 * {@link #update(long, float, byte[], byte[])} on the UI thread with a complete
 * visible-node snapshot. Records are 64-byte little-endian A11yNode (see
 * ui_host_abi_gen.h). Coordinates are logical; multiply by scale for pixels.
 */
public final class ProbeActivity extends NativeActivity {
    private static final int NODE_SIZE = 64;
    private static final int ROLE_LABEL = 6;
    private static final int ROLE_BUTTON = 7;
    private static final int FLAG_DISABLED = 8;

    private FrameLayout overlay;
    private final Map<Long, A11yView> views = new HashMap<>();
    private long token = 0;
    private float scale = 1f;
    private byte[] lastRecords;
    private byte[] lastUtf8;

    @Override
    protected void onCreate(Bundle savedInstanceState) {
        // Set up the overlay before super.onCreate(): native ANativeActivity_onCreate
        // may trigger an early update() call during super.onCreate().
        overlay = new FrameLayout(this);
        overlay.setBackgroundColor(Color.TRANSPARENT);
        super.onCreate(savedInstanceState);
        // NativeActivity draws into the full window. The content container starts
        // below the status bar and would offset every accessibility target.
        ((ViewGroup) getWindow().getDecorView()).addView(overlay, new ViewGroup.LayoutParams(
                ViewGroup.LayoutParams.MATCH_PARENT,
                ViewGroup.LayoutParams.MATCH_PARENT));
    }

    /** Called from native on the UI thread with a complete visible-node snapshot. */
    @SuppressWarnings("unused")
    private void update(long token, float scale, byte[] records, byte[] utf8) {
        if (overlay == null || records == null || utf8 == null) return;
        if (records.length % NODE_SIZE != 0) return;
        if (token == this.token && scale == this.scale
                && Arrays.equals(records, lastRecords)
                && Arrays.equals(utf8, lastUtf8)) {
            return; // unchanged: no per-frame post
        }
        this.token = token;
        this.scale = scale;
        this.lastRecords = records;
        this.lastUtf8 = utf8;

        ByteBuffer buf = ByteBuffer.wrap(records).order(ByteOrder.LITTLE_ENDIAN);
        Set<Long> seen = new HashSet<>();
        int count = records.length / NODE_SIZE;

        for (int i = 0; i < count; i++) {
            int b = i * NODE_SIZE;
            long id = buf.getLong(b);
            float x = buf.getFloat(b + 16);
            float y = buf.getFloat(b + 20);
            float w = buf.getFloat(b + 24);
            float h = buf.getFloat(b + 28);
            int labelAt = buf.getInt(b + 32);
            int labelLen = buf.getInt(b + 36);
            int valueAt = buf.getInt(b + 40);
            int valueLen = buf.getInt(b + 44);
            int role = buf.get(b + 56) & 0xFF;
            int flags = buf.get(b + 57) & 0xFF;

            if (!Float.isFinite(x) || !Float.isFinite(y)
                    || !Float.isFinite(w) || !Float.isFinite(h)) continue;
            if (w <= 0f || h <= 0f) continue;
            if (labelAt < 0 || labelLen <= 0 || labelAt > utf8.length - labelLen) continue;

            boolean isButton = role == ROLE_BUTTON;
            if (!isButton && role != ROLE_LABEL) continue;

            String label = new String(utf8, labelAt, labelLen, StandardCharsets.UTF_8);
            String value = "";
            if (valueAt >= 0 && valueLen > 0 && valueAt <= utf8.length - valueLen) {
                value = new String(utf8, valueAt, valueLen, StandardCharsets.UTF_8);
            }
            // Buttons speak their action value (e.g. "Switch to French"), else the label.
            String desc = isButton && !value.isEmpty() ? value : label;
            if (desc.isEmpty()) continue;

            seen.add(id);

            A11yView v = views.get(id);
            if (v == null) {
                v = new A11yView(id);
                views.put(id, v);
                overlay.addView(v);
            }
            v.setClickable(isButton);
            if (!desc.equals(v.getContentDescription())) v.setContentDescription(desc);
            v.setEnabled((flags & FLAG_DISABLED) == 0);

            FrameLayout.LayoutParams lp = (FrameLayout.LayoutParams) v.getLayoutParams();
            int left = Math.round(x * scale);
            int top = Math.round(y * scale);
            int width = Math.max(1, Math.round(w * scale));
            int height = Math.max(1, Math.round(h * scale));
            if (lp.leftMargin == left && lp.topMargin == top &&
                    lp.width == width && lp.height == height) continue;
            lp.leftMargin = left;
            lp.topMargin = top;
            lp.width = width;
            lp.height = height;
            v.setLayoutParams(lp);
        }

        // Drop stale nodes no longer in the snapshot.
        Iterator<Map.Entry<Long, A11yView>> it = views.entrySet().iterator();
        while (it.hasNext()) {
            Map.Entry<Long, A11yView> e = it.next();
            if (!seen.contains(e.getKey())) {
                overlay.removeView(e.getValue());
                it.remove();
            }
        }
    }

    /** Registered by native via RegisterNatives. Returns true if the press was handled. */
    private native boolean press(long token, long id);

    /**
     * Transparent view mirroring one semantic node. Draws nothing, never consumes
     * touch (Blood owns input), but is clickable via accessibility services.
     */
    private final class A11yView extends View {
        private final long id;

        A11yView(long id) {
            super(ProbeActivity.this);
            this.id = id;
            setImportantForAccessibility(IMPORTANT_FOR_ACCESSIBILITY_YES);
        }

        @Override
        public CharSequence getAccessibilityClassName() {
            return isClickable() ? "android.widget.Button" : "android.widget.TextView";
        }

        @Override
        public boolean performAccessibilityAction(int action, Bundle args) {
            if (action == AccessibilityNodeInfo.ACTION_CLICK && isClickable()) {
                return isEnabled() && isAttachedToWindow() && press(token, id);
            }
            return super.performAccessibilityAction(action, args);
        }

        @Override
        public boolean onTouchEvent(MotionEvent event) {
            return false;
        }
    }
}
