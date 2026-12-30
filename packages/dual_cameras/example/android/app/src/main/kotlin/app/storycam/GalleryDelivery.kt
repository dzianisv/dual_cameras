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
 *   saved the raw take) -> the row is swapped for the burned bytes
 *   (see [replace]: stage pending, verify, delete raw, publish).
 *   Same display name, same album; the gallery holds exactly one
 *   visible video for the take and it ends up carrying the map.
 * - The take has no row (fixture jobs enqueued without a recording,
 *   or the user deleted the row while the job ran) -> the burned
 *   file is inserted as the single row, in the same
 *   Pictures/StoryCam album Gal uses.
 *
 * Returns [REPLACED], [INSERTED] or [FAILED]. On FAILED the runner
 * falls back to its old Gal insert, so a native delivery failure
 * degrades to the pre-#284 behavior instead of losing the burn.
 * Ambiguous row identification is a FAILED, never a guess: the
 * fallback insert delivers the burn without touching another
 * take's row.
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
            // A previous attempt killed mid-swap can leave our own
            // invisible pending staging row behind; clear it first
            // so it can never be mistaken for (or shadow) a take.
            cleanupStaleStaging(context, original)
            when (val row = findRow(context, original)) {
                is RowLookup.Found -> {
                    replace(context, row, original, burned)
                    Log.i(TAG, "replaced gallery row ${row.uri} with ${burned.name}")
                    REPLACED
                }
                RowLookup.NotFound -> {
                    insert(context, burned)
                    Log.i(TAG, "inserted ${burned.name} (take had no gallery row)")
                    INSERTED
                }
                RowLookup.Ambiguous -> {
                    // Candidates exist but none is provably this
                    // take's raw save (no unique size match in the
                    // StoryCam album). Replacing a guessed row
                    // would destroy another take's video. Fail
                    // honestly; the runner's Gal fallback still
                    // delivers the burn as its own row.
                    Log.e(TAG, "ambiguous gallery rows for ${original.name}; not replacing")
                    FAILED
                }
            }
        } catch (t: Throwable) {
            Log.e(TAG, "gallery delivery failed for ${burned.name}", t)
            FAILED
        }
    }

    internal sealed interface RowLookup {
        data class Found(
            val uri: Uri,
            val displayName: String,
            val dateTakenMs: Long?,
        ) : RowLookup

        object NotFound : RowLookup
        object Ambiguous : RowLookup
    }

    /** One MediaStore candidate row, as [chooseRow] sees it. */
    internal data class CandidateRow(
        val id: Long,
        val displayName: String,
        val size: Long?,
        /** RELATIVE_PATH on Q+, the DATA path pre-Q; null if absent. */
        val albumPath: String?,
        val dateTakenMs: Long? = null,
    )

    internal sealed interface RowChoice {
        data class Chosen(val row: CandidateRow) : RowChoice
        object None : RowChoice
        object Ambiguous : RowChoice
    }

    /**
     * Decide which candidate (if any) is provably this take's raw
     * save. Pure, so the wrong-row cases are unit-testable without
     * a device (GalleryDeliveryTest).
     *
     * Rules — a row is chosen only when it cannot be another take:
     * - restricted to the StoryCam album (Movies/StoryCam) whenever
     *   the platform reports a path; a same-name row elsewhere is
     *   never this take's Gal save;
     * - the raw take's byte length must be known and exactly ONE
     *   album candidate must match it (Gal copies bytes verbatim,
     *   so the raw save's SIZE equals the file length). Zero
     *   matches with candidates present, several matches, or an
     *   unknown length are all Ambiguous — including the case a
     *   pre-existing exact-name row pushed this take's save to a
     *   suffixed name: the suffixed size match wins, the exact-name
     *   stranger is never selected on name alone.
     * - no album candidates at all is None (insert path).
     */
    internal fun chooseRow(
        candidates: List<CandidateRow>,
        rawLength: Long?,
    ): RowChoice {
        val inAlbum = candidates.filter { inStoryCamAlbum(it.albumPath) }
        if (inAlbum.isEmpty()) return RowChoice.None
        if (rawLength == null) return RowChoice.Ambiguous
        val sizeMatched = inAlbum.filter { it.size == rawLength }
        return when (sizeMatched.size) {
            1 -> RowChoice.Chosen(sizeMatched.single())
            else -> RowChoice.Ambiguous
        }
    }

    internal fun inStoryCamAlbum(albumPath: String?): Boolean {
        if (albumPath == null) return false
        val normalized = albumPath.trim('/').replace('\\', '/')
        // Gal's album route lands videos in Pictures/StoryCam
        // (verified in emulator smoke 52689642345: the raw row was
        // Pictures/StoryCam while a Movies/StoryCam insert was a
        // second row). Movies/StoryCam is also accepted: rows
        // inserted by the first #284 build live there. Q+
        // RELATIVE_PATH trailing slash varies by OEM; pre-Q DATA
        // is an absolute path ending in ".../<album>/<file>".
        return listOf(Environment.DIRECTORY_PICTURES, Environment.DIRECTORY_MOVIES)
            .any { dir ->
                normalized == "$dir/$ALBUM" ||
                    normalized.contains("/$dir/$ALBUM/")
            }
    }

    /** Staging-row display name for [original]'s swap. Distinct
     *  from every take name (never matches the stem+digits clash
     *  pattern), so a leaked staging row is never a candidate. */
    internal fun stagingName(originalName: String): String {
        val dot = originalName.lastIndexOf('.')
        val stem = if (dot > 0) originalName.substring(0, dot) else originalName
        return "$stem.delivering.mp4"
    }

    /**
     * Resolve the gallery row Gal created for [file]. Exact-name
     * rows AND Gal's stem+digits clash-suffixed rows are ALWAYS
     * queried (a pre-existing exact-name row is exactly when the
     * take's own save lands suffixed), then [chooseRow] requires a
     * unique size match inside the StoryCam album.
     */
    private fun findRow(context: Context, file: File): RowLookup {
        val name = file.name
        val dot = name.lastIndexOf('.')
        val stem = if (dot > 0) name.substring(0, dot) else name
        val ext = if (dot > 0) name.substring(dot) else ""
        val length = if (file.exists()) file.length() else null
        val resolver = context.contentResolver
        val collection = MediaStore.Video.Media.EXTERNAL_CONTENT_URI
        val pathColumn = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
            MediaStore.MediaColumns.RELATIVE_PATH
        } else {
            @Suppress("DEPRECATION")
            MediaStore.MediaColumns.DATA
        }
        // DATE_TAKEN joined MediaColumns in Q; projecting it on
        // older releases would fail the whole query.
        val projection = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
            arrayOf(
                MediaStore.MediaColumns._ID,
                MediaStore.MediaColumns.DISPLAY_NAME,
                MediaStore.MediaColumns.SIZE,
                MediaStore.MediaColumns.DATE_TAKEN,
                pathColumn,
            )
        } else {
            arrayOf(
                MediaStore.MediaColumns._ID,
                MediaStore.MediaColumns.DISPLAY_NAME,
                MediaStore.MediaColumns.SIZE,
                pathColumn,
            )
        }

        fun query(selection: String, args: Array<String>): List<CandidateRow> {
            val rows = mutableListOf<CandidateRow>()
            resolver.query(collection, projection, selection, args, null)?.use { c ->
                val idCol = c.getColumnIndexOrThrow(MediaStore.MediaColumns._ID)
                val nameCol = c.getColumnIndexOrThrow(MediaStore.MediaColumns.DISPLAY_NAME)
                val sizeCol = c.getColumnIndexOrThrow(MediaStore.MediaColumns.SIZE)
                val takenCol = c.getColumnIndex(MediaStore.MediaColumns.DATE_TAKEN)
                val pathCol = c.getColumnIndex(pathColumn)
                while (c.moveToNext()) {
                    rows.add(
                        CandidateRow(
                            id = c.getLong(idCol),
                            displayName = c.getString(nameCol) ?: "",
                            size = if (c.isNull(sizeCol)) null else c.getLong(sizeCol),
                            albumPath = if (pathCol >= 0 && !c.isNull(pathCol)) {
                                c.getString(pathCol)
                            } else {
                                null
                            },
                            dateTakenMs = if (takenCol >= 0 && !c.isNull(takenCol)) {
                                c.getLong(takenCol).takeIf { it > 0 }
                            } else {
                                null
                            },
                        )
                    )
                }
            }
            return rows
        }

        val exact = query("${MediaStore.MediaColumns.DISPLAY_NAME} = ?", arrayOf(name))
        val suffixPattern = Regex("^${Regex.escape(stem)}\\d+${Regex.escape(ext)}$")
        val suffixed = query(
            "${MediaStore.MediaColumns.DISPLAY_NAME} LIKE ?",
            arrayOf("$stem%$ext"),
        ).filter { suffixPattern.matches(it.displayName) }
        val candidates = (exact + suffixed).distinctBy { it.id }
        return when (val choice = chooseRow(candidates, length)) {
            is RowChoice.Chosen -> RowLookup.Found(
                uri = ContentUris.withAppendedId(collection, choice.row.id),
                displayName = choice.row.displayName,
                dateTakenMs = choice.row.dateTakenMs,
            )
            RowChoice.None -> RowLookup.NotFound
            RowChoice.Ambiguous -> RowLookup.Ambiguous
        }
    }

    /** Delete our own leftover pending staging rows for [original]
     *  (kill mid-swap). Best-effort: a leftover is invisible
     *  (IS_PENDING) and never a [findRow] candidate. */
    private fun cleanupStaleStaging(context: Context, original: File) {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.Q) return
        try {
            val resolver = context.contentResolver
            val collection = MediaStore.Video.Media.EXTERNAL_CONTENT_URI
            resolver.query(
                collection,
                arrayOf(MediaStore.MediaColumns._ID),
                "${MediaStore.MediaColumns.DISPLAY_NAME} = ? AND " +
                    "${MediaStore.MediaColumns.IS_PENDING} = 1",
                arrayOf(stagingName(original.name)),
                null,
            )?.use { c ->
                val idCol = c.getColumnIndexOrThrow(MediaStore.MediaColumns._ID)
                while (c.moveToNext()) {
                    val uri = ContentUris.withAppendedId(collection, c.getLong(idCol))
                    try {
                        resolver.delete(uri, null, null)
                    } catch (_: Throwable) {
                    }
                }
            }
        } catch (t: Throwable) {
            Log.w(TAG, "staging cleanup failed for ${original.name}", t)
        }
    }

    /**
     * Swap the raw row for the burned bytes, crash-safe (Stage 4
     * finding 3: no truncate-first overwrite of the gallery
     * original).
     *
     * Q+ order: (1) stage the burn as an invisible IS_PENDING row
     * in the album and verify its byte count; (2) delete the raw
     * row; (3) publish the staged row under the raw row's display
     * name. Every failure before step 2 leaves the raw row intact
     * (staged row deleted) so the runner's fallback insert yields
     * raw + burn, never corrupt + duplicate. A failure at step 3
     * deletes the staged row and fails, so the fallback insert
     * yields exactly one good video. A process kill between steps
     * leaves at worst an invisible pending row (cleaned by the
     * next delivery) plus either the intact raw row or no row —
     * never a truncated/corrupt visible video.
     */
    private fun replace(
        context: Context,
        row: RowLookup.Found,
        original: File,
        burned: File,
    ) {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.Q) {
            replaceLegacy(context, row, burned)
            return
        }
        val resolver = context.contentResolver
        val collection = MediaStore.Video.Media.EXTERNAL_CONTENT_URI
        val values = ContentValues().apply {
            put(MediaStore.MediaColumns.DISPLAY_NAME, stagingName(original.name))
            put(MediaStore.MediaColumns.MIME_TYPE, "video/mp4")
            put(
                MediaStore.MediaColumns.RELATIVE_PATH,
                "${Environment.DIRECTORY_PICTURES}/$ALBUM",
            )
            put(MediaStore.MediaColumns.SIZE, burned.length())
            put(MediaStore.MediaColumns.IS_PENDING, 1)
            row.dateTakenMs?.let { put(MediaStore.MediaColumns.DATE_TAKEN, it) }
        }
        val staged = resolver.insert(collection, values)
            ?: throw IllegalStateException("MediaStore staging insert returned null")
        var rawDeleted = false
        try {
            val stream = resolver.openOutputStream(staged, "w")
                ?: throw IllegalStateException("openOutputStream returned null for $staged")
            stream.use { out ->
                val copied = FileInputStream(burned).use { it.copyTo(out) }
                if (copied != burned.length()) {
                    throw IllegalStateException(
                        "staged copy short: $copied of ${burned.length()} bytes",
                    )
                }
                if (out is FileOutputStream) out.fd.sync()
            }
            // Burn fully staged and verified; only now touch the
            // raw row. A delete that does not remove it (row no
            // longer ours) aborts the swap with the raw intact.
            val deleted = resolver.delete(row.uri, null, null)
            if (deleted != 1) {
                throw IllegalStateException("raw row delete removed $deleted rows")
            }
            rawDeleted = true
            val publish = ContentValues().apply {
                put(MediaStore.MediaColumns.DISPLAY_NAME, row.displayName)
                put(MediaStore.MediaColumns.SIZE, burned.length())
                durationMs(burned)?.let { put(MediaStore.MediaColumns.DURATION, it) }
                put(MediaStore.MediaColumns.IS_PENDING, 0)
            }
            if (resolver.update(staged, publish, null, null) != 1) {
                throw IllegalStateException("staging publish updated no rows")
            }
        } catch (t: Throwable) {
            // Never leave the staged row behind: before the raw
            // delete the gallery keeps the intact raw take; after
            // it, removing the staged row lets the fallback insert
            // produce exactly one good video.
            try {
                resolver.delete(staged, null, null)
            } catch (_: Throwable) {
            }
            if (rawDeleted) {
                Log.e(TAG, "swap failed after raw delete; fallback insert will deliver", t)
            }
            throw t
        }
    }

    /** Pre-scoped-storage swap: write the burn beside the raw file
     *  and rename over it (atomic on the same filesystem), so a
     *  kill/IO failure mid-copy leaves the raw file intact. */
    private fun replaceLegacy(context: Context, row: RowLookup.Found, burned: File) {
        val resolver = context.contentResolver
        @Suppress("DEPRECATION")
        val dataColumn = MediaStore.MediaColumns.DATA
        var rawPath: String? = null
        resolver.query(row.uri, arrayOf(dataColumn), null, null, null)?.use { c ->
            if (c.moveToFirst()) {
                val col = c.getColumnIndex(dataColumn)
                if (col >= 0 && !c.isNull(col)) rawPath = c.getString(col)
            }
        }
        val rawFile = rawPath?.let { File(it) }
            ?: throw IllegalStateException("no DATA path for ${row.uri}")
        val temp = File(rawFile.parentFile, stagingName(rawFile.name))
        try {
            FileOutputStream(temp).use { out ->
                val copied = FileInputStream(burned).use { it.copyTo(out) }
                if (copied != burned.length()) {
                    throw IllegalStateException(
                        "staged copy short: $copied of ${burned.length()} bytes",
                    )
                }
                out.fd.sync()
            }
            if (!temp.renameTo(rawFile)) {
                throw IllegalStateException("rename over ${rawFile.path} failed")
            }
        } catch (t: Throwable) {
            try {
                temp.delete()
            } catch (_: Throwable) {
            }
            throw t
        }
        val values = ContentValues().apply {
            put(MediaStore.MediaColumns.SIZE, burned.length())
            durationMs(burned)?.let { put(MediaStore.MediaColumns.DURATION, it) }
        }
        try {
            resolver.update(row.uri, values, null, null)
        } catch (t: Throwable) {
            // Bytes already swapped; stale metadata is cosmetic.
            Log.w(TAG, "metadata refresh failed for ${row.uri}", t)
        }
        MediaScannerConnection.scanFile(
            context, arrayOf(rawFile.absolutePath), arrayOf("video/mp4"), null,
        )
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

    /** Insert the burned file as a new row in Pictures/StoryCam (the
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
                    "${Environment.DIRECTORY_PICTURES}/$ALBUM",
                )
                put(MediaStore.MediaColumns.SIZE, burned.length())
                put(MediaStore.MediaColumns.IS_PENDING, 1)
            }
            val uri = resolver.insert(collection, values)
                ?: throw IllegalStateException("MediaStore insert returned null")
            try {
                val stream = resolver.openOutputStream(uri, "w")
                    ?: throw IllegalStateException("openOutputStream returned null for $uri")
                stream.use { out ->
                    val copied = FileInputStream(burned).use { it.copyTo(out) }
                    if (copied != burned.length()) {
                        throw IllegalStateException(
                            "insert copy short: $copied of ${burned.length()} bytes",
                        )
                    }
                    if (out is FileOutputStream) out.fd.sync()
                }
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
                Environment.getExternalStoragePublicDirectory(Environment.DIRECTORY_PICTURES),
                ALBUM,
            )
            albumDir.mkdirs()
            val target = File(albumDir, burned.name)
            val temp = File(albumDir, stagingName(burned.name))
            try {
                FileOutputStream(temp).use { out ->
                    val copied = FileInputStream(burned).use { it.copyTo(out) }
                    if (copied != burned.length()) {
                        throw IllegalStateException(
                            "insert copy short: $copied of ${burned.length()} bytes",
                        )
                    }
                    out.fd.sync()
                }
                if (!temp.renameTo(target)) {
                    throw IllegalStateException("rename to ${target.path} failed")
                }
            } catch (t: Throwable) {
                try {
                    temp.delete()
                } catch (_: Throwable) {
                }
                throw t
            }
            MediaScannerConnection.scanFile(
                context, arrayOf(target.absolutePath), arrayOf("video/mp4"), null,
            )
        }
    }
}
