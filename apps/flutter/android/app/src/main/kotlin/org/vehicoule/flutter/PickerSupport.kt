package org.vehicoule.flutter

import android.content.ContentResolver
import android.content.Intent
import android.database.Cursor
import android.net.Uri
import android.os.Bundle
import android.provider.DocumentsContract
import java.io.IOException
import java.io.InputStream
import java.util.Locale
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CompletableDeferred

private val audioExtensions = setOf(
    "aac",
    "aif",
    "aiff",
    "alac",
    "amr",
    "ape",
    "caf",
    "dff",
    "dsf",
    "flac",
    "m4a",
    "mid",
    "midi",
    "mka",
    "mp3",
    "mp4a",
    "oga",
    "ogg",
    "opus",
    "spx",
    "wav",
    "wave",
    "wma",
    "wv",
)

internal enum class PickerRequest(val code: Int) {
    AUDIO(0x5641),
    FOLDER(0x5642),
}

internal sealed interface PickerOutcome<out T> {
    data class Selected<T>(val value: T) : PickerOutcome<T>
    data object Cancelled : PickerOutcome<Nothing>
    data object Failed : PickerOutcome<Nothing>
}

// Serializes Activity picker launches and ignores mismatched or stale activity results.
internal class DocumentPickerSlot<T> {
    private data class Pending<T>(
        val request: PickerRequest,
        val deferred: CompletableDeferred<T?>,
    )

    private var active: Pending<T>? = null

    suspend fun pick(
        request: PickerRequest,
        canLaunch: () -> Boolean,
        launch: (PickerRequest) -> Unit,
    ): PickerOutcome<T> {
        if (active != null || !canLaunch()) return PickerOutcome.Failed
        val pending = Pending(request, CompletableDeferred<T?>())
        active = pending
        return try {
            launch(request)
            val value = pending.deferred.await()
            if (value == null) PickerOutcome.Cancelled else PickerOutcome.Selected(value)
        } catch (cancelled: CancellationException) {
            throw cancelled
        } catch (_: Exception) {
            PickerOutcome.Failed
        } finally {
            if (active === pending) active = null
        }
    }

    fun onResult(requestCode: Int, ok: Boolean, value: T?): Boolean {
        val request = PickerRequest.entries.firstOrNull { it.code == requestCode } ?: return false
        val current = active
        if (current != null && current.request == request) {
            current.deferred.complete(if (ok) value else null)
        }
        return true
    }

    fun cancel() {
        active?.deferred?.complete(null)
    }
}

internal fun audioPickerIntent(): Intent = Intent(Intent.ACTION_OPEN_DOCUMENT).apply {
    addCategory(Intent.CATEGORY_OPENABLE)
    type = "audio/*"
    putExtra(Intent.EXTRA_LOCAL_ONLY, true)
}

// Explicitly request persisted read-only SAF tree access without write flags.
internal fun folderPickerIntent(): Intent = Intent(Intent.ACTION_OPEN_DOCUMENT_TREE).apply {
    putExtra(Intent.EXTRA_LOCAL_ONLY, true)
    addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION)
    addFlags(Intent.FLAG_GRANT_PERSISTABLE_URI_PERMISSION)
}

internal data class FolderBounds(
    val maxDepth: Int = 32,
    val maxDirectories: Int = 4_096,
    val maxEntries: Int = 50_000,
    val maxFileBytes: Long = 512L * 1024 * 1024,
)

internal data class TreeRoot(
    val documentId: String,
    val title: String,
)

internal data class TreeDocument(
    val id: String,
    val displayName: String?,
    val mimeType: String?,
    val size: Long?,
    val lastModified: Long?,
    val isDirectory: Boolean,
    val isVirtual: Boolean = false,
)

internal class FolderLimitExceededException : RuntimeException("Folder traversal bound exceeded")

internal fun fallbackFolderTitle(displayName: String?, rootDocumentId: String?): String =
    displayName?.trim()?.take(512)?.ifBlank { null }
        ?: rootDocumentId
            ?.substringAfterLast(':')
            ?.trimEnd('/')
            ?.substringAfterLast('/')
            ?.trim()
            ?.take(512)
            ?.ifBlank { null }
        ?: "Folder"

internal fun isAudioDocument(
    displayName: String?,
    mimeType: String?,
    isDirectory: Boolean,
    isVirtual: Boolean,
): Boolean {
    if (isDirectory || isVirtual) return false
    val normalizedMime = mimeType?.trim()?.lowercase(Locale.ROOT)
    if (!normalizedMime.isNullOrEmpty()) {
        if (normalizedMime.startsWith("audio/") || normalizedMime == "application/ogg") return true
        if (normalizedMime != "application/octet-stream") return false
    }
    val trimmed = displayName?.trim() ?: return false
    val dot = trimmed.lastIndexOf('.')
    if (dot <= 0 || dot == trimmed.lastIndex) return false
    val extension = trimmed.substring(dot + 1).lowercase(Locale.ROOT)
    return extension in audioExtensions
}

internal interface DocumentTreeAccess {
    fun isValidTreeUri(uri: String): Boolean
    fun hasPersistedReadGrant(uri: String): Boolean
    fun takePersistableReadGrant(uri: String)
    fun releasePersistableReadGrant(uri: String)
    fun inspectRoot(treeUri: String): TreeRoot
    fun listChildren(treeUri: String, directoryId: String, maxRows: Int): List<TreeDocument>
    fun openDocument(treeUri: String, documentId: String): InputStream
}

internal class AndroidDocumentTreeAccess(
    private val contentResolver: ContentResolver,
) : DocumentTreeAccess {
    override fun isValidTreeUri(uri: String): Boolean {
        val parsed = runCatching { Uri.parse(uri) }.getOrNull() ?: return false
        if (parsed.scheme != ContentResolver.SCHEME_CONTENT) return false
        if (!DocumentsContract.isTreeUri(parsed)) return false
        return !runCatching { DocumentsContract.getTreeDocumentId(parsed) }.getOrNull().isNullOrBlank()
    }

    override fun hasPersistedReadGrant(uri: String): Boolean {
        if (!isValidTreeUri(uri)) return false
        val parsed = Uri.parse(uri)
        return contentResolver.persistedUriPermissions.any { it.uri == parsed && it.isReadPermission }
    }

    override fun takePersistableReadGrant(uri: String) {
        if (!isValidTreeUri(uri)) throw SecurityException("Invalid tree URI")
        contentResolver.takePersistableUriPermission(
            Uri.parse(uri),
            Intent.FLAG_GRANT_READ_URI_PERMISSION,
        )
    }

    override fun releasePersistableReadGrant(uri: String) {
        if (!isValidTreeUri(uri)) return
        contentResolver.releasePersistableUriPermission(
            Uri.parse(uri),
            Intent.FLAG_GRANT_READ_URI_PERMISSION,
        )
    }

    override fun inspectRoot(treeUri: String): TreeRoot {
        if (!isValidTreeUri(treeUri)) throw IOException("Invalid tree URI")
        val parsed = Uri.parse(treeUri)
        val rootId = DocumentsContract.getTreeDocumentId(parsed)
        val rootUri = DocumentsContract.buildDocumentUriUsingTree(parsed, rootId)
        val projection = arrayOf(
            DocumentsContract.Document.COLUMN_DOCUMENT_ID,
            DocumentsContract.Document.COLUMN_DISPLAY_NAME,
            DocumentsContract.Document.COLUMN_MIME_TYPE,
        )
        val cursor = contentResolver.query(rootUri, projection, null, null, null)
            ?: throw IOException("Document provider returned null root cursor")
        cursor.use {
            if (!it.moveToFirst()) throw IOException("Document provider root not found")
            val nameCol = it.getColumnIndex(DocumentsContract.Document.COLUMN_DISPLAY_NAME)
            val mimeCol = it.getColumnIndex(DocumentsContract.Document.COLUMN_MIME_TYPE)
            val mime = runCatching {
                if (mimeCol >= 0 && !it.isNull(mimeCol)) it.getString(mimeCol) else null
            }.getOrNull()
            if (mime != null && mime != DocumentsContract.Document.MIME_TYPE_DIR) {
                throw IOException("Document tree root is not a directory")
            }
            val displayName = runCatching {
                if (nameCol >= 0 && !it.isNull(nameCol)) it.getString(nameCol) else null
            }.getOrNull()
            return TreeRoot(rootId, fallbackFolderTitle(displayName, rootId))
        }
    }

    override fun listChildren(treeUri: String, directoryId: String, maxRows: Int): List<TreeDocument> {
        if (!isValidTreeUri(treeUri)) throw IOException("Invalid tree URI")
        val parsed = Uri.parse(treeUri)
        val childrenUri = DocumentsContract.buildChildDocumentsUriUsingTree(parsed, directoryId)
        val projection = arrayOf(
            DocumentsContract.Document.COLUMN_DOCUMENT_ID,
            DocumentsContract.Document.COLUMN_DISPLAY_NAME,
            DocumentsContract.Document.COLUMN_MIME_TYPE,
            DocumentsContract.Document.COLUMN_SIZE,
            DocumentsContract.Document.COLUMN_LAST_MODIFIED,
            DocumentsContract.Document.COLUMN_FLAGS,
        )
        val cursor = contentResolver.query(childrenUri, projection, null, null, null)
            ?: throw IOException("Document provider returned null children cursor")
        return readChildDocumentsCursor(cursor, maxRows)
    }

    override fun openDocument(treeUri: String, documentId: String): InputStream {
        if (!isValidTreeUri(treeUri)) throw IOException("Invalid tree URI")
        val docUri = DocumentsContract.buildDocumentUriUsingTree(Uri.parse(treeUri), documentId)
        return contentResolver.openInputStream(docUri)
            ?: throw IOException("Document provider returned null input stream")
    }
}

internal data class CursorExtrasState(
    val loading: Boolean = false,
    val error: String? = null,
)

internal fun readCursorExtras(extras: Bundle?): CursorExtrasState {
    if (extras == null) return CursorExtrasState()
    val loading = extras.getBoolean(DocumentsContract.EXTRA_LOADING, false)
    val error = extras.getCharSequence(DocumentsContract.EXTRA_ERROR)
        ?.toString()
        ?.trim()
        ?.ifEmpty { null }
    return CursorExtrasState(loading = loading, error = error)
}

internal fun readChildDocumentsCursor(
    cursor: Cursor,
    maxRows: Int,
    readExtras: (Cursor) -> CursorExtrasState = { readCursorExtras(it.extras) },
): List<TreeDocument> {
    fun ensureCompleteExtras(current: Cursor) {
        val extras = readExtras(current)
        if (extras.loading) {
            throw IOException("Document provider returned incomplete loading cursor")
        }
        if (!extras.error.isNullOrBlank()) {
            throw IOException("Document provider reported directory error: ${extras.error}")
        }
    }

    cursor.use {
        ensureCompleteExtras(it)
        val idCol = it.getColumnIndex(DocumentsContract.Document.COLUMN_DOCUMENT_ID)
        if (idCol < 0) throw IOException("Document provider omitted document ID column")
        val mimeCol = it.getColumnIndex(DocumentsContract.Document.COLUMN_MIME_TYPE)
        if (mimeCol < 0) throw IOException("Document provider omitted MIME type column")
        val nameCol = it.getColumnIndex(DocumentsContract.Document.COLUMN_DISPLAY_NAME)
        val sizeCol = it.getColumnIndex(DocumentsContract.Document.COLUMN_SIZE)
        val modCol = it.getColumnIndex(DocumentsContract.Document.COLUMN_LAST_MODIFIED)
        val flagsCol = it.getColumnIndex(DocumentsContract.Document.COLUMN_FLAGS)

        val entries = ArrayList<TreeDocument>()
        while (it.moveToNext()) {
            if (entries.size >= maxRows) throw FolderLimitExceededException()
            val docId = if (!it.isNull(idCol)) it.getString(idCol) else null
            if (docId.isNullOrBlank()) throw IOException("Document provider returned blank document ID")
            val mime = if (!it.isNull(mimeCol)) it.getString(mimeCol)?.trim() else null
            if (mime.isNullOrBlank()) throw IOException("Document provider returned blank MIME type")
            val name = runCatching {
                if (nameCol >= 0 && !it.isNull(nameCol)) it.getString(nameCol) else null
            }.getOrNull()
            val size = runCatching {
                if (sizeCol >= 0 && !it.isNull(sizeCol)) it.getLong(sizeCol) else null
            }.getOrNull()
            val lastModified = runCatching {
                if (modCol >= 0 && !it.isNull(modCol)) it.getLong(modCol) else null
            }.getOrNull()
            val flags = runCatching {
                if (flagsCol >= 0 && !it.isNull(flagsCol)) it.getInt(flagsCol) else 0
            }.getOrDefault(0)
            entries.add(
                TreeDocument(
                    id = docId,
                    displayName = name,
                    mimeType = mime,
                    size = size,
                    lastModified = lastModified,
                    isDirectory = mime.equals(DocumentsContract.Document.MIME_TYPE_DIR, ignoreCase = true),
                    isVirtual = (flags and DocumentsContract.Document.FLAG_VIRTUAL_DOCUMENT) != 0,
                ),
            )
        }
        ensureCompleteExtras(it)
        return entries
    }
}
