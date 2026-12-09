package app.storycam

import android.app.Activity
import android.content.Context
import android.content.Intent
import android.os.Handler
import android.os.Looper
import android.util.Log
import androidx.core.app.NotificationManagerCompat
import androidx.core.content.FileProvider
import androidx.work.ExistingWorkPolicy
import androidx.work.OneTimeWorkRequestBuilder
import androidx.work.OutOfQuotaPolicy
import androidx.work.WorkInfo
import androidx.work.WorkManager
import androidx.work.workDataOf
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import java.io.File
import java.util.UUID
import java.util.concurrent.ConcurrentHashMap
import java.util.concurrent.Executors

/**
 * Scheduling + stop plumbing shared by the UI channel, the worker and
 * the notification Stop receiver (issue #139).
 */
object CaptionJobScheduler {
    private const val TAG = "CaptionJobs"

    // Terminal stage wording from the record's burn decision
    // (Stage 4 Finding 2): a map-only burn never takes the
    // caption label. Mirrors CaptionJobWorker's helpers,
    // including the native-settled derivation: a last stage of
    // "Adding map to video" means the map burn was in flight
    // with no words (Stage 4 Finding 4).
    private fun isMapBurnFailure(record: CaptionJobStore.Record): Boolean =
        record.mapOnly || !record.captionsOn ||
            record.stage == "Adding map to video" ||
            // A failure settling after stop() overwrote the stage
            // (watchdog/interrupted while cancelling) was still
            // burning the map.
            record.stage == "Stopping map burn"

    private fun failedStage(record: CaptionJobStore.Record): String =
        if (isMapBurnFailure(record)) {
            "Map burn failed"
        } else {
            "Captions failed"
        }

    /**
     * True when a stop lands on a map burn (Stage 4 delta
     * Finding 1): captions off, the runner's persisted mapOnly,
     * or the burn in flight — the record's stage is "Adding map
     * to video" while a captions-on no-speech take burns its map
     * (mapOnly is only reported on settle), and "Stopping map
     * burn" after stop() overwrote it. Mirrors the failedStage
     * derivation so stopping/stopped name the burn in flight,
     * not captionsOn.
     */
    private fun isMapBurn(record: CaptionJobStore.Record): Boolean =
        record.mapOnly || !record.captionsOn ||
            record.stage == "Adding map to video" ||
            record.stage == "Stopping map burn"

    private fun stoppedStage(record: CaptionJobStore.Record): String =
        if (isMapBurn(record)) {
            "Map burn stopped"
        } else {
            "Captions stopped"
        }

    // Live worker engines, by job id: invoking the entry sends the
    // runner its `cancel` call. WorkManager cancellation alone only
    // stops the worker coroutine; the Dart runner also needs the
    // signal so it can abort the model download / transcription
    // promptly instead of at the next stage boundary.
    private val engineCancels = ConcurrentHashMap<String, () -> Unit>()

    fun registerEngineCancel(jobId: String, cancel: () -> Unit) {
        engineCancels[jobId] = cancel
    }

    fun unregisterEngineCancel(jobId: String) {
        engineCancels.remove(jobId)
    }

    /** Enqueue (or replace) the unique one-time work for [jobId]. */
    fun enqueueWork(context: Context, jobId: String) {
        val request = OneTimeWorkRequestBuilder<CaptionJobWorker>()
            .setInputData(workDataOf(CaptionJobWorker.KEY_JOB_ID to jobId))
            // Expedited: a caption job is user-initiated work that
            // must start promptly and run to completion in the
            // foreground. Without it, a worker started from the
            // background (deferred start, process-death restart)
            // can be denied foreground promotion on API 31+ and
            // WorkManager stops it after ~10 minutes — mid
            // download/transcribe/burn. The worker supplies the
            // required getForegroundInfo() override; when the
            // expedited quota is exhausted the request degrades to
            // regular work instead of failing.
            .setExpedited(OutOfQuotaPolicy.RUN_AS_NON_EXPEDITED_WORK_REQUEST)
            .build()
        WorkManager.getInstance(context).enqueueUniqueWork(
            jobId,
            ExistingWorkPolicy.REPLACE,
            request,
        )
    }

    /**
     * Stop a job: mark it cancelling, signal the live runner (if
     * any), and cancel the unique work. The worker's cancellation
     * path writes the terminal cancelled record (or honors a
     * `complete` that lands inside its grace window); a job whose
     * worker never started is settled by [reconcile].
     */
    fun stop(context: Context, jobId: String) {
        CaptionJobStore.update(context, jobId) {
            if (CaptionJobStore.State.isActive(it.state)) {
                // Name the burn in flight, not captionsOn (Stage 4
                // delta Finding 1): a captions-on no-speech take
                // in its map burn reads "Stopping map burn". The
                // stage check must read the pre-stop stage, so it
                // is evaluated before the assignment overwrites it.
                val mapBurn = isMapBurn(it)
                it.state = CaptionJobStore.State.CANCELLING
                it.stage = if (mapBurn) {
                    "Stopping map burn"
                } else {
                    "Stopping captions"
                }
            }
        }
        try {
            engineCancels[jobId]?.invoke()
        } catch (t: Throwable) {
            Log.w(TAG, "engine cancel signal failed for $jobId", t)
        }
        WorkManager.getInstance(context).cancelUniqueWork(jobId)
    }

    /**
     * Settle records whose work is gone but whose record never reached
     * a terminal state (process death between the worker's last write
     * and its return, or a stop that landed while no worker was
     * running). Terminal records are never touched: the worker writes
     * the outcome before returning, so a finished work item with a
     * non-terminal record means the outcome was lost, not that it
     * succeeded.
     */
    fun reconcile(context: Context) {
        val workManager = WorkManager.getInstance(context)
        for (record in CaptionJobStore.all(context)) {
            if (CaptionJobStore.State.isTerminal(record.state)) continue
            val infos = try {
                workManager.getWorkInfosForUniqueWork(record.id).get()
            } catch (t: Throwable) {
                Log.w(TAG, "work lookup failed for ${record.id}", t)
                continue
            }
            val state = infos.firstOrNull()?.state
            when {
                state == null || state == WorkInfo.State.CANCELLED -> {
                    // WorkInfo CANCELLED only comes from
                    // cancelUniqueWork, i.e. a user stop — and stop()
                    // marks the record CANCELLING first. A record
                    // that is not CANCELLING but has no live work
                    // lost its outcome to a system stop or process
                    // death: settle it as interrupted, not as
                    // "Captions stopped".
                    CaptionJobStore.update(context, record.id) {
                        if (!CaptionJobStore.State.isTerminal(it.state)) {
                            if (it.state == CaptionJobStore.State.CANCELLING) {
                                if (isMapBurn(it)) it.mapOnly = true
                                it.state = CaptionJobStore.State.CANCELLED
                                it.stage = stoppedStage(it)
                            } else {
                                if (isMapBurnFailure(it)) it.mapOnly = true
                                it.state = CaptionJobStore.State.FAILED
                                it.stage = failedStage(it)
                                it.error = "Caption job was interrupted. " +
                                    "Your original video is kept."
                            }
                        }
                    }
                }
                state == WorkInfo.State.FAILED ||
                    state == WorkInfo.State.SUCCEEDED -> {
                    CaptionJobStore.update(context, record.id) {
                        if (!CaptionJobStore.State.isTerminal(it.state)) {
                            if (isMapBurnFailure(it)) it.mapOnly = true
                            it.state = CaptionJobStore.State.FAILED
                            it.stage = failedStage(it)
                            it.error = "Caption job was interrupted. " +
                                "Your original video is kept."
                        }
                    }
                }
                // ENQUEUED / BLOCKED / RUNNING: the work is alive (or
                // will run); leave the record to the worker.
                else -> Unit
            }
        }
    }
}

/**
 * `dual_cameras_example/caption_jobs` — the UI-side bridge (issue
 * #139). Registered in MainActivity on the UI engine; the worker
 * speaks the runner protocol on its own engine under the same
 * channel name (see CaptionJobWorker).
 *
 * - `enqueue {mp4, language, captionsOn, mapManifest}` -> job id (String)
 * - `list` -> [{id, state, status, stage, progress, complete,
 *   noSpeech, output, error}]
 * - `cancel {id}` / `stop {id}` -> stop the job
 * - `retry {id}` -> job id, for failed/cancelled jobs
 * - `open {id}` / `share {id}` -> view / share the job's output
 * - `notificationsEnabled` -> Boolean
 */
object CaptionJobsChannel {
    const val NAME = "dual_cameras_example/caption_jobs"
    private const val TAG = "CaptionJobs"

    private val ioExecutor = Executors.newSingleThreadExecutor()
    private val mainHandler = Handler(Looper.getMainLooper())

    fun handle(activity: Activity, call: MethodCall, result: MethodChannel.Result) {
        when (call.method) {
            "enqueue" -> enqueue(activity, call, result)
            "list" -> list(activity, result)
            "cancel", "stop" -> {
                val id = call.argument<String>("id")
                if (id == null) {
                    result.error("invalid_args", "id required", null)
                } else {
                    CaptionJobScheduler.stop(activity, id)
                    result.success(null)
                }
            }
            "retry" -> retry(activity, call, result)
            "open" -> open(activity, call, result)
            "share" -> share(activity, call, result)
            "notificationsEnabled" -> result.success(
                NotificationManagerCompat.from(activity)
                    .areNotificationsEnabled(),
            )
            else -> result.notImplemented()
        }
    }

    private fun enqueue(activity: Activity, call: MethodCall, result: MethodChannel.Result) {
        val mp4 = call.argument<String>("mp4")
        if (mp4.isNullOrEmpty()) {
            return result.error("enqueue_failed", "mp4 required", null)
        }
        if (!File(mp4).exists()) {
            return result.error(
                "enqueue_failed", "video file no longer exists", null)
        }
        val language = call.argument<String>("language") ?: ""
        // Issue #139 flip: captions-off takes queue map-only jobs,
        // and the map manifest travels with the job so the runner
        // burns the map circle in the same pass as the captions.
        val captionsOn = call.argument<Boolean>("captionsOn") ?: true
        val mapManifest = call.argument<String>("mapManifest")
        val now = System.currentTimeMillis()
        val record = CaptionJobStore.Record(
            id = UUID.randomUUID().toString(),
            mp4 = mp4,
            language = language,
            state = CaptionJobStore.State.QUEUED,
            stage = "Waiting to start",
            progress = 0,
            output = null,
            error = null,
            noSpeech = false,
            captionsOn = captionsOn,
            mapManifest = mapManifest,
            createdAt = now,
            updatedAt = now,
        )
        try {
            CaptionJobStore.put(activity, record)
            CaptionJobScheduler.enqueueWork(activity, record.id)
            Log.i(TAG, "queued caption job ${record.id} for ${File(mp4).name} " +
                "captionsOn=$captionsOn map=${mapManifest != null}")
            result.success(record.id)
        } catch (t: Throwable) {
            Log.e(TAG, "enqueue failed", t)
            result.error(
                "enqueue_failed", t.message ?: t.javaClass.simpleName, null)
        }
    }

    private fun list(activity: Activity, result: MethodChannel.Result) {
        // Reconciliation queries WorkManager's database: keep it off
        // the platform thread, then complete the result on it.
        ioExecutor.execute {
            val payload = try {
                CaptionJobScheduler.reconcile(activity)
                CaptionJobStore.all(activity).map { it.toPayload() }
            } catch (t: Throwable) {
                Log.e(TAG, "list failed", t)
                null
            }
            mainHandler.post {
                if (payload == null) {
                    result.error("list_failed", "could not load caption jobs", null)
                } else {
                    result.success(payload)
                }
            }
        }
    }

    private fun retry(activity: Activity, call: MethodCall, result: MethodChannel.Result) {
        val id = call.argument<String>("id")
            ?: return result.error("invalid_args", "id required", null)
        val record = CaptionJobStore.get(activity, id)
            ?: return result.error("unknown_job", "caption job not found", null)
        if (record.state != CaptionJobStore.State.FAILED &&
            record.state != CaptionJobStore.State.CANCELLED
        ) {
            return result.success(null)
        }
        if (!File(record.mp4).exists()) {
            return result.error(
                "retry_failed", "original video no longer exists", null)
        }
        // Honest-failure guard (Stage 4 Finding 1c): a retry
        // re-runs the persisted manifest, so validate its frames
        // before re-enqueueing. The burner draws fallback discs
        // for missing snapshots instead of failing — without this
        // check a retry into missing frames reported success with
        // blank discs. Settle the job failed with the reason
        // instead; the runner repeats the check at burn time.
        val framesError = mapFramesError(record)
        if (framesError != null) {
            Log.w(TAG, "retry of $id refused: $framesError")
            val updated = CaptionJobStore.update(activity, id) {
                it.state = CaptionJobStore.State.FAILED
                it.stage = "Map burn failed"
                it.error = framesError
                it.mapOnly = true
                it.output = null
                it.noSpeech = false
            }
            if (updated != null) {
                CaptionJobNotifications.notifyFailed(activity, updated)
            }
            return result.success(id)
        }
        CaptionJobStore.update(activity, id) {
            it.state = CaptionJobStore.State.QUEUED
            it.stage = "Waiting to start"
            it.progress = 0
            it.output = null
            it.error = null
            it.noSpeech = false
            it.mapOnly = false
        }
        CaptionJobScheduler.enqueueWork(activity, id)
        result.success(id)
    }

    private fun open(activity: Activity, call: MethodCall, result: MethodChannel.Result) {
        val file = outputFile(activity, call, result) ?: return
        try {
            val intent = Intent(Intent.ACTION_VIEW).apply {
                setDataAndType(contentUri(activity, file), mimeFor(file))
                addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION)
            }
            activity.startActivity(intent)
            result.success(null)
        } catch (t: Throwable) {
            Log.e(TAG, "open failed for ${file.name}", t)
            result.error(
                "open_failed", t.message ?: t.javaClass.simpleName, null)
        }
    }

    private fun share(activity: Activity, call: MethodCall, result: MethodChannel.Result) {
        val file = outputFile(activity, call, result) ?: return
        try {
            val intent = Intent(Intent.ACTION_SEND).apply {
                type = mimeFor(file)
                putExtra(Intent.EXTRA_STREAM, contentUri(activity, file))
                addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION)
            }
            activity.startActivity(Intent.createChooser(intent, "Share video"))
            result.success(null)
        } catch (t: Throwable) {
            Log.e(TAG, "share failed for ${file.name}", t)
            result.error(
                "share_failed", t.message ?: t.javaClass.simpleName, null)
        }
    }

    /**
     * Null when the record's map manifest can still burn (no
     * manifest, an unreadable one the runner will degrade, or a
     * frames dir with every named snapshot present); otherwise the
     * honest failure to settle the job with (Stage 4 Finding 1c).
     * Visibility-only frames name no file and are skipped.
     */
    private fun mapFramesError(record: CaptionJobStore.Record): String? {
        val manifest = record.mapManifest ?: return null
        val json = try {
            org.json.JSONObject(manifest)
        } catch (t: Throwable) {
            // Malformed manifest: the runner degrades it to a
            // captions-only burn, so it must not block the retry.
            return null
        }
        val dir = json.optString("dir")
        if (dir.isEmpty()) return null
        val framesDir = File(dir)
        if (!framesDir.isDirectory) {
            return "Map frames missing: the map snapshots for this " +
                "video are gone. Your original video is kept."
        }
        val frames = json.optJSONArray("frames") ?: return null
        for (i in 0 until frames.length()) {
            val file = frames.optJSONObject(i)?.let {
                if (it.isNull("file")) null else it.optString("file")
            }
            if (file.isNullOrEmpty()) continue
            if (!File(framesDir, file).isFile) {
                return "Map frames missing: snapshot $file is gone. " +
                    "Your original video is kept."
            }
        }
        return null
    }

    /** Resolve the job's output file, completing [result] with an error on failure. */
    private fun outputFile(
        activity: Activity,
        call: MethodCall,
        result: MethodChannel.Result,
    ): File? {
        val id = call.argument<String>("id")
        if (id == null) {
            result.error("invalid_args", "id required", null)
            return null
        }
        val record = CaptionJobStore.get(activity, id)
        val output = record?.output
        if (record == null || output == null) {
            result.error("not_ready", "caption job has no output yet", null)
            return null
        }
        val file = File(output)
        if (!file.exists()) {
            result.error("not_ready", "captioned video no longer exists", null)
            return null
        }
        return file
    }

    private fun contentUri(activity: Activity, file: File) =
        FileProvider.getUriForFile(
            activity,
            "${activity.packageName}.fileprovider",
            file.canonicalFile,
        )

    private fun mimeFor(file: File): String =
        if (file.name.endsWith(".mp4", ignoreCase = true)) "video/mp4" else "video/*"
}
