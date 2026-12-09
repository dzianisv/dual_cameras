package app.storycam

import android.content.Context
import android.content.pm.ServiceInfo
import android.os.Build
import android.os.Handler
import android.os.Looper
import android.util.Log
import androidx.work.CoroutineWorker
import androidx.work.ForegroundInfo
import androidx.work.WorkerParameters
import io.flutter.FlutterInjector
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.embedding.engine.FlutterEngineGroup
import io.flutter.embedding.engine.dart.DartExecutor
import io.flutter.plugin.common.MethodChannel
import io.flutter.plugins.GeneratedPluginRegistrant
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.NonCancellable
import kotlinx.coroutines.withContext
import kotlinx.coroutines.withTimeoutOrNull

/**
 * Runs one caption job headlessly (issue #139).
 *
 * Starts a FlutterEngine from a shared [FlutterEngineGroup] with the
 * Dart entrypoint `captionJobMain`, then speaks the runner's existing
 * channel protocol on that engine's messenger (same channel name as
 * the UI bridge; the messengers are different, so the two handlers
 * never collide):
 *
 * - Dart calls `ready` -> native replies `{mp4, language, cancelled}`.
 * - Dart calls `progress {stage, progress}` -> record + foreground
 *   notification update.
 * - Dart calls `complete {path, noSpeech}` -> the record is written
 *   succeeded with the runner's noSpeech flag (this write is the
 *   `complete` noSpeech forwarding the UI `list` payload carries),
 *   terminal notification posted.
 * - Dart calls `failed {error}` / `cancelled {error}` -> record
 *   written failed/cancelled.
 * - Native calls `cancel` on the worker channel to stop the runner.
 *
 * No retry: a Dart-reported failure is a job failure (the UI offers
 * Retry), and noSpeech is a success outcome, never a retry trigger.
 */
class CaptionJobWorker(
    appContext: Context,
    params: WorkerParameters,
) : CoroutineWorker(appContext, params) {

    companion object {
        const val KEY_JOB_ID = "jobId"
        private const val TAG = "CaptionJobs"

        // How long a stop waits for the Dart runner to acknowledge
        // `cancelled` before the record is written cancelled directly
        // and the engine is torn down. The runner checks cancellation
        // between pipeline stages; a burn already in flight finishes
        // its native pass first, hence a grace window rather than an
        // instant kill. If `complete` lands inside the window it wins:
        // the burn genuinely finished.
        private const val CANCEL_GRACE_MS = 5_000L

        // One group for the process: spawned engines share the loaded
        // Dart snapshot and native libraries with each other.
        @Volatile
        private var engineGroup: FlutterEngineGroup? = null

        private fun group(context: Context): FlutterEngineGroup =
            engineGroup ?: synchronized(this) {
                engineGroup ?: FlutterEngineGroup(context.applicationContext)
                    .also { engineGroup = it }
            }
    }

    private enum class Outcome { COMPLETED, FAILED, CANCELLED }

    override suspend fun doWork(): Result {
        val jobId = inputData.getString(KEY_JOB_ID)
            ?: return Result.failure()
        val record = CaptionJobStore.get(applicationContext, jobId)
            ?: run {
                Log.w(TAG, "worker started for unknown job $jobId")
                return Result.failure()
            }
        if (CaptionJobStore.State.isTerminal(record.state)) {
            // A duplicate run (e.g. REPLACE racing a finished job):
            // the record already carries the outcome.
            return if (record.complete) Result.success() else Result.failure()
        }
        if (record.state == CaptionJobStore.State.CANCELLING) {
            // Stopped before the worker ever ran: no engine needed.
            CaptionJobStore.update(applicationContext, jobId) {
                it.state = CaptionJobStore.State.CANCELLED
                it.stage = "Captions stopped"
            }
            return Result.failure()
        }

        val running = CaptionJobStore.update(applicationContext, jobId) {
            it.state = CaptionJobStore.State.RUNNING
            it.stage = "Preparing speech model"
            it.progress = 0
            it.error = null
        } ?: return Result.failure()

        try {
            setForeground(foregroundInfo(running))
        } catch (t: Throwable) {
            // A foreground-start failure (e.g. the API 34+ dataSync
            // quota) must not fail the job outright: run without the
            // foreground notification; progress still lands in the
            // record and the in-app list.
            Log.w(TAG, "setForeground failed for $jobId; continuing", t)
        }

        val outcome = runEngine(jobId)
        return when (outcome) {
            Outcome.COMPLETED -> Result.success()
            Outcome.FAILED, Outcome.CANCELLED -> Result.failure()
        }
    }

    private suspend fun runEngine(jobId: String): Outcome {
        val outcome = CompletableDeferred<Outcome>()
        var engine: FlutterEngine? = null
        var channel: MethodChannel? = null
        try {
            withContext(Dispatchers.Main) {
                val created = group(applicationContext).createAndRunEngine(
                    applicationContext,
                    DartExecutor.DartEntrypoint(
                        FlutterInjector.instance().flutterLoader()
                            .findAppBundlePath(),
                        "captionJobMain",
                    ),
                )
                engine = created
                try {
                    // Spawned engines need the app's plugins (path
                    // provider, sherpa FFI registrant, analytics):
                    // register explicitly. GeneratedPluginRegistrant
                    // guards each plugin add, so this is safe even if
                    // the group already registered them.
                    GeneratedPluginRegistrant.registerWith(created)
                } catch (t: Throwable) {
                    Log.w(TAG, "plugin registration for job engine", t)
                }
                val workerChannel = MethodChannel(
                    created.dartExecutor.binaryMessenger,
                    CaptionJobsChannel.NAME,
                )
                channel = workerChannel
                workerChannel.setMethodCallHandler { call, result ->
                    handleRunnerCall(jobId, call.method, call.arguments, result, outcome)
                }
                CaptionJobScheduler.registerEngineCancel(jobId) {
                    Handler(Looper.getMainLooper()).post {
                        workerChannel.invokeMethod("cancel", null)
                    }
                }
            }
            return outcome.await()
        } catch (e: CancellationException) {
            // WorkManager stopped this worker (notification Stop, UI
            // Stop, or REPLACE). Ask the runner to stop and give it a
            // grace window to acknowledge; a `complete` inside the
            // window wins over the stop.
            val acknowledged = withContext(NonCancellable) {
                channel?.let { ch ->
                    Handler(Looper.getMainLooper()).post {
                        ch.invokeMethod("cancel", null)
                    }
                }
                withTimeoutOrNull(CANCEL_GRACE_MS) { outcome.await() }
            }
            if (acknowledged == null) {
                CaptionJobStore.update(applicationContext, jobId) {
                    if (!CaptionJobStore.State.isTerminal(it.state)) {
                        it.state = CaptionJobStore.State.CANCELLED
                        it.stage = "Captions stopped"
                    }
                }
                CaptionJobNotifications.cancelForeground(applicationContext, jobId)
            }
            val settled = CaptionJobStore.get(applicationContext, jobId)
            if (settled?.complete == true) return Outcome.COMPLETED
            throw e
        } finally {
            CaptionJobScheduler.unregisterEngineCancel(jobId)
            withContext(NonCancellable) {
                withContext(Dispatchers.Main) {
                    try {
                        channel?.setMethodCallHandler(null)
                        engine?.destroy()
                    } catch (t: Throwable) {
                        Log.w(TAG, "job engine teardown failed", t)
                    }
                }
            }
        }
    }

    private fun handleRunnerCall(
        jobId: String,
        method: String,
        arguments: Any?,
        result: MethodChannel.Result,
        outcome: CompletableDeferred<Outcome>,
    ) {
        val args = arguments as? Map<*, *>
        when (method) {
            "ready" -> {
                val record = CaptionJobStore.get(applicationContext, jobId)
                if (record == null) {
                    result.error("unknown_job", "caption job not found", null)
                    outcome.complete(Outcome.FAILED)
                    return
                }
                result.success(
                    mapOf(
                        "mp4" to record.mp4,
                        "language" to record.language,
                        "cancelled" to (
                            record.state == CaptionJobStore.State.CANCELLING ||
                                record.state == CaptionJobStore.State.CANCELLED
                            ),
                    ),
                )
            }
            "progress" -> {
                val stage = args?.get("stage") as? String
                val progress = (args?.get("progress") as? Number)?.toInt()
                val updated = CaptionJobStore.update(applicationContext, jobId) {
                    if (!CaptionJobStore.State.isTerminal(it.state)) {
                        if (stage != null) it.stage = stage
                        if (progress != null) it.progress = progress.coerceIn(0, 100)
                    }
                }
                if (updated != null &&
                    !CaptionJobStore.State.isTerminal(updated.state)
                ) {
                    // Fire-and-forget: the Dart runner already dedups
                    // to whole-percent changes, so this cannot spam.
                    setForegroundAsync(foregroundInfo(updated))
                }
                result.success(null)
            }
            "complete" -> {
                val path = args?.get("path") as? String
                val noSpeech = args?.get("noSpeech") == true
                val updated = CaptionJobStore.update(applicationContext, jobId) {
                    it.state = CaptionJobStore.State.SUCCEEDED
                    it.output = path
                    it.noSpeech = noSpeech
                    it.progress = 100
                    it.error = null
                    it.stage = if (noSpeech) "No speech detected" else "Captions ready"
                }
                if (updated != null) {
                    CaptionJobNotifications.notifyComplete(applicationContext, updated)
                }
                result.success(null)
                outcome.complete(Outcome.COMPLETED)
            }
            "failed" -> {
                val error = args?.get("error") as? String
                val updated = CaptionJobStore.update(applicationContext, jobId) {
                    it.state = CaptionJobStore.State.FAILED
                    it.error = error
                    it.stage = "Captions failed"
                }
                if (updated != null) {
                    CaptionJobNotifications.notifyFailed(applicationContext, updated)
                }
                result.success(null)
                outcome.complete(Outcome.FAILED)
            }
            "cancelled" -> {
                CaptionJobStore.update(applicationContext, jobId) {
                    if (!CaptionJobStore.State.isTerminal(it.state)) {
                        it.state = CaptionJobStore.State.CANCELLED
                        it.stage = "Captions stopped"
                    }
                }
                CaptionJobNotifications.cancelForeground(applicationContext, jobId)
                result.success(null)
                outcome.complete(Outcome.CANCELLED)
            }
            else -> result.notImplemented()
        }
    }

    private fun foregroundInfo(record: CaptionJobStore.Record): ForegroundInfo {
        val notification =
            CaptionJobNotifications.progressNotification(applicationContext, record)
        val id = CaptionJobNotifications.foregroundId(record.id)
        return if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
            ForegroundInfo(
                id,
                notification,
                ServiceInfo.FOREGROUND_SERVICE_TYPE_DATA_SYNC,
            )
        } else {
            ForegroundInfo(id, notification)
        }
    }
}
