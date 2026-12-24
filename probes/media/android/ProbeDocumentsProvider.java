package org.vehicoule.mediacheck;

import android.content.ContentProvider;
import android.content.ContentValues;
import android.content.Context;
import android.content.UriPermission;
import android.database.Cursor;
import android.net.Uri;
import android.os.ParcelFileDescriptor;
import java.io.File;
import java.io.FileNotFoundException;
import java.util.HashSet;
import java.util.Set;

/**
 * A real Android ContentProvider that serves generated WAV and UTF-8 book
 * files via content://org.vehicoule.mediacheck.docs/... URIs and enforces an
 * explicit per-URI grant table checked in openFile(). When a URI grant is
 * revoked, openFile() throws a real SecurityException, mirroring Android SAF
 * revokeUriPermission semantics. The backing files live in an
 * external-simulated staging directory and are never modified by grant or
 * revocation — only the grant table changes.
 */
public final class ProbeDocumentsProvider extends ContentProvider {
    public static final String AUTHORITY = "org.vehicoule.mediacheck.docs";

    private static final Set<String> GRANTS = new HashSet<>();
    private static File stagingDir;

    public static void init(Context context, File dir) {
        stagingDir = dir;
        synchronized (GRANTS) {
            GRANTS.clear();
        }
    }

    public static void grant(String documentId) {
        synchronized (GRANTS) {
            GRANTS.add(documentId);
        }
    }

    public static void revoke(String documentId) {
        synchronized (GRANTS) {
            GRANTS.remove(documentId);
        }
    }

    public static boolean isGranted(String documentId) {
        synchronized (GRANTS) {
            return GRANTS.contains(documentId);
        }
    }

    private static String documentId(Uri uri) {
        if (uri == null || !AUTHORITY.equals(uri.getAuthority())) return null;
        String path = uri.getPath();
        if (path == null) return null;
        // Strip the leading slash: "/audio_v1.wav" -> "audio_v1.wav".
        return path.length() > 1 ? path.substring(1) : null;
    }

    @Override
    public boolean onCreate() {
        return true;
    }

    @Override
    public ParcelFileDescriptor openFile(Uri uri, String mode) throws FileNotFoundException {
        String docId = documentId(uri);
        if (docId == null) throw new FileNotFoundException("bad uri: " + uri);
        if (!"r".equals(mode)) throw new FileNotFoundException("mode not supported: " + mode);
        synchronized (GRANTS) {
            if (!GRANTS.contains(docId)) {
                throw new SecurityException("uri grant revoked: " + uri);
            }
        }
        if (stagingDir == null) throw new FileNotFoundException("provider not initialized");
        File file = new File(stagingDir, docId);
        if (!file.exists()) throw new FileNotFoundException("missing backing file: " + docId);
        return ParcelFileDescriptor.open(file, ParcelFileDescriptor.MODE_READ_ONLY);
    }

    @Override
    public Cursor query(Uri uri, String[] projection, String selection,
            String[] selectionArgs, String sortOrder) {
        return null;
    }

    @Override
    public String getType(Uri uri) {
        String docId = documentId(uri);
        if (docId == null) return null;
        if (docId.endsWith(".wav")) return "audio/wav";
        if (docId.endsWith(".txt")) return "text/plain";
        return "application/octet-stream";
    }

    @Override
    public Uri insert(Uri uri, ContentValues values) {
        throw new UnsupportedOperationException("insert not supported");
    }

    @Override
    public int delete(Uri uri, String selection, String[] selectionArgs) {
        throw new UnsupportedOperationException("delete not supported");
    }

    @Override
    public int update(Uri uri, ContentValues values, String selection, String[] selectionArgs) {
        throw new UnsupportedOperationException("update not supported");
    }
}
