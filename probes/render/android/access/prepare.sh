#!/bin/sh
# Replace only the pinned no-op accessibility callback in a generated host.
set -eu
awk '
    /^BLOOD_ANDROID_EXPORT uint64_t blood_ui_a11y_update\(/ {
        print "#include \"bridge.h\""
        stub = 1
        found++
    }
    stub && /^    \(void\)host;/ {
        print "    (void)removed_ptr; (void)removed_len; (void)focus_id; (void)focus_changed;"
        print "    BloodAndroidHost *s = blood_android_borrow_lookup_pinned(host);"
        print "    if (!s) return 0;"
        print "    bool ok = probe_publish(s, nodes_ptr, nodes_len, text_bytes_ptr, text_bytes_len);"
        print "    (void)blood_android_unpin(s);"
        print "    return ok ? 1u : 0u;"
        replaced++
        skip = 1
    }
    skip && /^}/ { stub = skip = 0 }
    skip { next }
    { print }
    $0 == "    if (activity == NULL || activity->callbacks == NULL) return;" {
        print "    if (!probe_register(activity)) return;"
        registered++
    }
    END { if (skip || found != 1 || replaced != 1 || registered != 1) exit 1 }
' "$UI_ANDROID_PKG/host/native_activity.c" > "$OUT/native_activity_access.c"
"$NDK_CC" -std=c23 -Wall -Wextra -Werror -fPIC -O2 -fvisibility=hidden -c \
    -I android/access -I "$UI_ANDROID_PKG/host" -I "$OUT/include/android/host" \
    "$OUT/native_activity_access.c" -o "$OUT/host/native_activity.o"

sed -e 's/android:hasCode="false"/android:hasCode="true"/' \
    -e 's/android.app.NativeActivity/org.vehicoule.rendercheck.ProbeActivity/' \
    android/AndroidManifest.xml > "$OUT/AndroidManifest.xml"
classes=$(mktemp -d "$OUT/classes.XXXXXX")
trap 'find "$classes" -type f -name "*.class" -delete; find "$classes" -depth -type d -empty -delete' EXIT
"$JAVA_HOME/bin/javac" --release 11 -classpath "$PLATFORM_DIR/android.jar" \
    -d "$classes" android/access/ProbeActivity.java
"$BT/d8" --min-api 28 --lib "$PLATFORM_DIR/android.jar" --output "$OUT" \
    "$classes"/org/vehicoule/rendercheck/*.class
