package app.storycam

import android.content.ContentUris
import android.content.ContentValues
import android.content.Context
import android.media.MediaMetadataRetriever
import android.media.MediaScannerConnection
import android.net.Uri
import android.os.Build
import android.os.Environment
import android.provider.MediaStore
import android.util.Log
import java.io.File
import java.io.FileInputStream
import java.io.FileOutputStream

/**
 * One gallery video per take (issue #284).
 *
 * The recording flow saves the raw take to the gallery at stop time
 * (save-first, issue #87), and a background caption/map job later
 * produces the take's final form — the burned video. Before #284 the
 * runner inserted that burn as a SECOND gallery video, so every
 * recording with the map (or captions) on appeared twice: first
 * without the map, then with it.
 *
 * Delivery now goes through here, called by [CaptionJobWorker] when
 * the runner reports a finished burn:
 *
 * - The take already has a gallery row (the normal case: `_stop`
 *   saved the raw take) -> the row's CONTENT is replaced with the
 *   burned bytes. Same row, same display name; size and duration
 *   are refreshed so gallery apps do not keep advertising the raw
 *   take's metadata. The gallery holds exactly one video for the
 *   take at every instant, and it ends up carrying the map.
 * - The take has no row (fixture jobs enqueued without a recording,
 *   or the user deleted the row while the job ran) -> the burned
 *   file is inserted as the single row, in the same
 *   Movies/StoryCam album Gal uses.
 *
 * Returns [REPLACED], [INSERTED] or [FAILED]. On FAILED the runner
 * falls back to its old Gal insert, so a native delivery failure
 * degrades to the pre-#284 behavior instead of losing the burn.
 */
object GalleryDelivery {
    private const val TAG = "GalleryDelivery"
    private const val ALBUM = "StoryCam"

    const val REPLACED = "replaced"
    const val INSERTED = "inserted"
    const val FAILED = "failed"

    fun deliver(context: Context, original: File, burned: File): String {
        if (!burned.exists() || burned.length() == 0L) {
            Log.e(TAG, "burned file missing or empty: ${burned.path}")
            return FAILED
        }
        return try {
            when (val row = findRow(context, original)) {
                is RowLookup.Found -> {
                    replace(context, row.uri, burned)
                    Log.i(TAG, "replaced gallery row ${row.uri} with ${burned.name}")
                    REPLACED
                }
                RowLookup.NotFound -> {
                    insert(context, burned)
                    Log.i(TAG, "inserted ${burned.name} (take had no gallery row)")
                    INSERTED
                }
                RowLookup.Ambiguous -> {
                    // Several same-name rows and no size match to
                    // tell them apart: replacing the wrong one would
                    // corrupt another take's video. Fail honestly;
                    // the runner's Gal fallback still delivers the
                    // burn as its own row.
                    Log.e(TAG, "ambiguous gallery rows for ${original.name}; not replacing")
                    FAILED
                }
            }
        } catch (t: Throwable) {
            Log.e(TAG, "gallery delivery failed for ${burned.name}", t)
            FAILED
        }
    }

    private sealed interface RowLookup {
        data class Found(val uri: Uri) : RowLookup
        object NotFound : RowLookup
        object Ambiguous : RowLookup
    }

    /**
     * Resolve the gallery row Gal created for [file], mirroring
     * ShareChannel.findGalleryRow's disambiguation (A-F1): exact
     * DISPLAY_NAME matches plus Gal's stem+digits clash suffixes,
     * preferring a SIZE match (Gal copies bytes verbatim), then a
     * single exact-name row, then a single candidate. Anything else
     * is ambiguous — never guess between same-name rows.
     */
    private fun findRow(context: Context, file: File): RowLookup {
        val name = file.name
        val dot = name.lastIndexOf('.')
        val stem = if (dot > 0) name.substring(0, dot) else name
        val ext = if (dot > 0) name.substring(dot) else ""
        val length = if (file.exists()) file.length() else null
        val resolver = context.contentResolver
        val collection = MediaStore.Video.Media.EXTERNAL_CONTENT_URI
        val projection = arrayOf(
            MediaStore.MediaColumns._ID,
            MediaStore.MediaColumns.DISPLAY_NAME,
            MediaStore.MediaColumns.SIZE,
            MediaStore.MediaColumns.DATE_ADDED,
        )
        data class Row(val id: Long, val displayName: String, val size: Long?, val added: Long)

        fun query(selection: String, args: Array<String>): List<Row> {
            val rows = mutableListOf<Row>()
            resolver.query(collection, projection, selection, args, null)?.use { c ->
                val idCol = c.getColumnIndexOrThrow(MediaStore.MediaColumns._ID)
                val nameCol = c.getColumnIndexOrThrow(MediaStore.MediaColumns.DISPLAY_NAME)
                val sizeCol = c.getColumnIndexOrThrow(MediaStore.MediaColumns.SIZE)
                val addedCol = c.getColumnIndexOrThrow(MediaStore.MediaColumns.DATE_ADDED)
                while (c.moveToNext()) {
                    rows.add(
                        Row(
                            id = c.getLong(idCol),
                            displayName = c.getString(nameCol) ?: "",
                            size = if (c.isNull(sizeCol)) null else c.getLong(sizeCol),
                            added = c.getLong(addedCol),
                        )
                    )
                }
            }
            return rows
        }

        val exact = query("${MediaStore.MediaColumns.DISPLAY_NAME} = ?", arrayOf(name))
        val suffixPattern = Regex("^${Regex.escape(stem)}\\d*${Regex.escape(ext)}$")
        val suffixed = if (exact.isEmpty()) {
            query(
                "${MediaStore.MediaColumns.DISPLAY_NAME} LIKE ?",
                arrayOf("$stem%$ext"),
            ).filter { suffixPattern.matches(it.displayName) }
        } else {
            emptyList()
        }
        val candidates = exact + suffixed
        if (candidates.isEmpty()) return RowLookup.NotFound
        val sizeMatched = if (length != null) {
            candidates.filter { it.size == length }
        } else {
            emptyList()
        }
        val chosen = when {
            sizeMatched.isNotEmpty() -> sizeMatched.maxByOrNull { it.added }
            exact.size == 1 -> exact.first()
            candidates.size == 1 -> candidates.first()
            else -> null
        } ?: return RowLookup.Ambiguous
        return RowLookup.Found(ContentUris.withAppendedId(collection, chosen.id))
    }

    /** Overwrite the row's bytes with the burned video and refresh
     *  the cached size/duration columns. */
    private fun replace(context: Context, rowUri: Uri, burned: File) {
        val resolver = context.contentResolver
        val out = resolver.openOutputStream(rowUri, "wt")
            ?: throw IllegalStateException("openOutputStream returned null for $rowUri")
        out.use { stream ->
            FileInputStream(burned).use { it.copyTo(stream) }
        }
        val values = ContentValues().apply {
            put(MediaStore.MediaColumns.SIZE, burned.length())
            durationMs(burned)?.let { put(MediaStore.MediaColumns.DURATION, it) }
        }
        try {
            resolver.update(rowUri, values, null, null)
        } catch (t: Throwable) {
            // The bytes are already replaced; stale metadata is a
            // cosmetic risk, not a delivery failure.
            Log.w(TAG, "metadata refresh failed for $rowUri", t)
        }
    }

    private fun durationMs(file: File): Long? {
        val retriever = MediaMetadataRetriever()
        return try {
            retriever.setDataSource(file.absolutePath)
            retriever.extractMetadata(MediaMetadataRetriever.METADATA_KEY_DURATION)
                ?.toLongOrNull()
        } catch (t: Throwable) {
            null
        } finally {
            try {
                retriever.release()
            } catch (_: Throwable) {
            }
        }
    }

    /** Insert the burned file as a new row in Movies/StoryCam (the
     *  album Gal saves to), for takes that have no row to replace. */
    private fun insert(context: Context, burned: File) {
        val resolver = context.contentResolver
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
            val collection = MediaStore.Video.Media.EXTERNAL_CONTENT_URI
            val values = ContentValues().apply {
                put(MediaStore.MediaColumns.DISPLAY_NAME, burned.name)
                put(MediaStore.MediaColumns.MIME_TYPE, "video/mp4")
                put(
                    MediaStore.MediaColumns.RELATIVE_PATH,
                    "${Environment.DIRECTORY_MOVIES}/$ALBUM",
                )
                put(MediaStore.MediaColumns.SIZE, burned.length())
                put(MediaStore.MediaColumns.IS_PENDING, 1)
            }
            val uri = resolver.insert(collection, values)
                ?: throw IllegalStateException("MediaStore insert returned null")
            try {
                val stream = resolver.openOutputStream(uri, "w")
                    ?: throw IllegalStateException("openOutputStream returned null for $uri")
                stream.use { out -> FileInputStream(burned).use { it.copyTo(out) } }
                val publish = ContentValues().apply {
                    put(MediaStore.MediaColumns.IS_PENDING, 0)
                }
                resolver.update(uri, publish, null, null)
            } catch (t: Throwable) {
                // Never leave a pending, half-written row behind.
                try {
                    resolver.delete(uri, null, null)
                } catch (_: Throwable) {
                }
                throw t
            }
        } else {
            // Pre-scoped-storage: write into the public album dir and
            // let the media scanner index it (the legacy Gal route).
            @Suppress("DEPRECATION")
            val albumDir = File(
                Environment.getExternalStoragePublicDirectory(Environment.DIRECTORY_MOVIES),
                ALBUM,
            )
            albumDir.mkdirs()
            val target = File(albumDir, burned.name)
            FileOutputStream(target).use { out ->
                FileInputStream(burned).use { it.copyTo(out) }
            }
            MediaScannerConnection.scanFile(
                context, arrayOf(target.absolutePath), arrayOf("video/mp4"), null,
            )
        }
    }
}
