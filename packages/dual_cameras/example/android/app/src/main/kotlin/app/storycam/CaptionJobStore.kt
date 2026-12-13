package app.storycam

import android.content.Context
import android.util.Log
import org.json.JSONArray
import org.json.JSONObject
import java.io.File

/**
 * Durable caption-job records (issue #139 native scheduler).
 *
 * One JSON file in filesDir holds every job record. The record is the
 * single source of truth the UI reads through the `list` channel call:
 * the worker writes the Dart runner's terminal outcome — including the
 * `complete` noSpeech flag — into the record, and `list` forwards it.
 * That forwarding is the residual this scheduler exists to close: a
 * background no-speech finish must reach the UI as noSpeech so it does
 * not request an in-app review.
 *
 * All access is serialized on [lock]; writes go to a temp file that is
 * renamed over the store file, so a process death mid-write cannot
 * leave a torn store behind.
 */
object CaptionJobStore {
    private const val TAG = "CaptionJobs"
    private const val FILE_NAME = "caption_jobs.json"

    // The job list is a status surface, not an archive: keep the newest
    // records and drop older terminal ones so the store cannot grow
    // without bound.
    private const val MAX_RECORDS = 20

    private val lock = Any()

    /** Job states. The Dart side parses these exact strings. */
    object State {
        const val QUEUED = "queued"
        const val RUNNING = "running"
        const val CANCELLING = "cancelling"
        const val SUCCEEDED = "succeeded"
        const val FAILED = "failed"
        const val CANCELLED = "cancelled"

        fun isTerminal(state: String): Boolean =
            state == SUCCEEDED || state == FAILED || state == CANCELLED

        fun isActive(state: String): Boolean =
            state == QUEUED || state == RUNNING || state == CANCELLING
    }

    data class Record(
        val id: String,
        val mp4: String,
        val language: String,
        var state: String,
        var stage: String,
        var progress: Int,
        var output: String?,
        var error: String?,
        var noSpeech: Boolean,
        // Issue #139 flip: whether captions were on at enqueue, and
        // the take's map manifest JSON (null = no map burn). Defaults
        // keep pre-flip records parseable: captions on, no map.
        val captionsOn: Boolean = true,
        val mapManifest: String? = null,
        // Set by the runner's `complete` when the burn burned no
        // words (map-only output): stage/notification labels name
        // the map, never captions (foreground parity, N-G).
        var mapOnly: Boolean = false,
        val createdAt: Long,
        var updatedAt: Long,
    ) {
        /** True once the runner reported `complete` (burn or no-speech). */
        val complete: Boolean get() = state == State.SUCCEEDED

        fun toJson(): JSONObject = JSONObject().apply {
            put("id", id)
            put("mp4", mp4)
            put("language", language)
            put("state", state)
            put("stage", stage)
            put("progress", progress)
            put("output", output ?: JSONObject.NULL)
            put("error", error ?: JSONObject.NULL)
            put("noSpeech", noSpeech)
            put("captionsOn", captionsOn)
            put("mapManifest", mapManifest ?: JSONObject.NULL)
            put("mapOnly", mapOnly)
            put("createdAt", createdAt)
            put("updatedAt", updatedAt)
        }

        /**
         * The `list` channel payload. Carries the Dart-parsed fields
         * (id/state/stage/progress/output/error/noSpeech) plus
         * `complete` and a `status` mirror of `state`, so the payload
         * states the runner's completion explicitly (issue #139
         * acceptance). Extra keys are ignored by the Dart parser.
         */
        fun toPayload(): Map<String, Any?> = mapOf(
            "id" to id,
            "state" to state,
            "status" to state,
            "stage" to stage,
            "progress" to progress,
            "complete" to complete,
            "noSpeech" to noSpeech,
            "captionsOn" to captionsOn,
            // The take's source file: the UI maps a succeeded job
            // back to its take so the last-video twin points at the
            // burned output (foreground parity, issue #49 flip fix).
            // Pre-flip records have no mp4 key; Dart defaults to ''.
            "mp4" to mp4,
            // The runner's burn-phase decision (Stage 4 Finding 2):
            // the Dart label keys its failed/cancelled wording on
            // this, so a captions-on no-speech map burn failure
            // reads "Map burn failed", not "Captions failed".
            "mapOnly" to mapOnly,
            "mapManifest" to mapManifest,
            "output" to output,
            "error" to error,
        )

        companion object {
            fun fromJson(json: JSONObject): Record = Record(
                id = json.getString("id"),
                mp4 = json.optString("mp4"),
                language = json.optString("language"),
                state = json.optString("state", State.QUEUED),
                stage = json.optString("stage", "Waiting to start"),
                progress = json.optInt("progress", 0).coerceIn(0, 100),
                output = json.optStringOrNull("output"),
                error = json.optStringOrNull("error"),
                noSpeech = json.optBoolean("noSpeech", false),
                captionsOn = json.optBoolean("captionsOn", true),
                mapManifest = json.optStringOrNull("mapManifest"),
                mapOnly = json.optBoolean("mapOnly", false),
                createdAt = json.optLong("createdAt", 0L),
                updatedAt = json.optLong("updatedAt", 0L),
            )
        }
    }

    fun all(context: Context): List<Record> = synchronized(lock) {
        readLocked(context).sortedByDescending { it.createdAt }
    }

    fun get(context: Context, id: String): Record? = synchronized(lock) {
        readLocked(context).firstOrNull { it.id == id }
    }

    fun put(context: Context, record: Record) {
        synchronized(lock) {
            val records = readLocked(context).toMutableList()
            val index = records.indexOfFirst { it.id == record.id }
            record.updatedAt = System.currentTimeMillis()
            if (index >= 0) records[index] = record else records.add(record)
            writeLocked(context, prune(records))
        }
    }

    /**
     * Mutate one record in place. Returns the updated record, or null
     * when the job is unknown. Terminal records are never mutated by
     * progress-style updates: [mutate] decides via the record it sees.
     */
    fun update(
        context: Context,
        id: String,
        mutate: (Record) -> Unit,
    ): Record? = synchronized(lock) {
        val records = readLocked(context).toMutableList()
        val record = records.firstOrNull { it.id == id } ?: return null
        mutate(record)
        record.updatedAt = System.currentTimeMillis()
        writeLocked(context, records)
        record
    }

    private fun prune(records: List<Record>): List<Record> {
        if (records.size <= MAX_RECORDS) return records
        val sorted = records.sortedByDescending { it.createdAt }
        val kept = sorted.take(MAX_RECORDS).toMutableList()
        // Never prune an active job, even if it fell out of the window.
        sorted.drop(MAX_RECORDS)
            .filter { State.isActive(it.state) }
            .forEach { kept.add(it) }
        return kept
    }

    private fun storeFile(context: Context): File =
        File(context.filesDir, FILE_NAME)

    private fun readLocked(context: Context): List<Record> {
        val file = storeFile(context)
        if (!file.exists()) return emptyList()
        return try {
            val array = JSONArray(file.readText())
            List(array.length()) { Record.fromJson(array.getJSONObject(it)) }
        } catch (t: Throwable) {
            // A corrupt store must not wedge every list/enqueue call:
            // log and start empty. Jobs whose records are lost fail
            // reconciliation as unknown and their work is orphaned;
            // the originals are untouched.
            Log.e(TAG, "caption job store unreadable; starting empty", t)
            emptyList()
        }
    }

    private fun writeLocked(context: Context, records: List<Record>) {
        val array = JSONArray()
        records.forEach { array.put(it.toJson()) }
        val file = storeFile(context)
        val temp = File(context.filesDir, "$FILE_NAME.tmp")
        temp.writeText(array.toString())
        if (!temp.renameTo(file)) {
            // renameTo can fail across filesystems; same-dir rename
            // should not, but fall back to a direct write rather than
            // losing the update.
            file.writeText(array.toString())
            temp.delete()
        }
    }
}

private fun JSONObject.optStringOrNull(name: String): String? =
    if (isNull(name)) null else optString(name).ifEmpty { null }
