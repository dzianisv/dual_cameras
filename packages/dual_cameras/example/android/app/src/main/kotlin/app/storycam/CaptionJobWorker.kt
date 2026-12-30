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
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock
import kotlinx.coroutines.withContext
import kotlinx.coroutines.withTimeoutOrNull
import java.util.concurrent.Executors

/**
 * Runs one caption job headlessly (issue #139).
 *
 * Starts a FlutterEngine from a shared [FlutterEngineGroup] with the
 * Dart entrypoint `captionJobMain`, then speaks the runner's existing
 * channel protocol on that engine's messenger (same channel name as
 * the UI bridge; the messengers are different, so the two handlers
 * never collide):
 *
 * - Dart calls `ready` -> native replies `{mp4, language, cancelled,
 *   captionsOn, mapManifest}`.
 * - Dart calls `progress {stage, progress}` -> record + foreground
 *   notification update + WorkManager progress (setProgressAsync,
 *   issue #291). During the burn the runner forwards the burner's
 *   real per-frame fraction (frame PTS / source duration, relayed
 *   by CaptionsChannel as `burnProgress`), mapped onto the burn
 *   stage's 75-95 band, so the bar moves through the encode instead
 *   of sitting at 75 until `complete`.
 * - Dart calls `deliverBurned {mp4, output}` after a successful burn
 *   -> [GalleryDelivery] replaces the raw take's gallery row content
 *   with the burned video (or inserts it when the take has no row),
 *   so the take lands in the gallery exactly once, with the map
 *   (issue #284). Replies "replaced" / "inserted" / "failed"; on
 *   "failed" the runner falls back to its own Gal insert.
 * - Dart calls `complete {path, noSpeech, mapOnly}` -> the record is written
 *   succeeded with the runner's noSpeech flag (this write is the
 *   `complete` noSpeech forwarding the UI `list` payload carries),
 *   terminal notification posted.
 * - Dart calls `failed {error, mapOnly}` / `cancelled {error,
 *   mapOnly}` -> record written failed/cancelled, with the
 *   runner's burn-phase mapOnly decision persisted for labeling.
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

        // WorkManager progress keys (issue #291): the runner's
        // stage/progress, published via setProgressAsync so the
        // WorkInfo carries the same progress as the record.
        const val KEY_STAGE = "stage"
        const val KEY_PROGRESS = "progress"
        private const val TAG = "CaptionJobs"

        // How long a stop waits for the Dart runner to acknowledge
        // `cancelled` before the record is written cancelled directly
        // and the engine is torn down. The runner checks cancellation
        // between pipeline stages; a burn already in flight finishes
        // its native pass first, hence a grace window rather than an
        // instant kill. If `complete` lands inside the window it wins:
        // the burn genuinely finished.
        private const val CANCEL_GRACE_MS = 5_000L

        // Hard bound on one job. The pipeline is model download
        // (first run only, tens of MB) + transcription + burn encode
        // of a short clip: minutes on a slow device, not tens of
        // minutes. 30 minutes is generous headroom for a slow
        // network download plus a long clip, while still settling a
        // hung Dart side (entrypoint error, stuck burn) as FAILED
        // instead of holding the engine, the foreground service and
        // a RUNNING record forever. WorkManager imposes no runtime
        // limit on a foregrounded worker, so the bound lives here.
        private const val JOB_TIMEOUT_MS = 30 * 60_000L

        // Written when the job ends without the runner reporting an
        // outcome and without the user stopping it (timeout, system
        // stop): FAILED with this error, never CANCELLED.
        private const val INTERRUPTED_ERROR =
            "Caption job was interrupted. Your original video is kept."

        // Preparation watchdogs (issue #139, proof run 48286205685:
        // a job sat at "Preparing speech model", progress 0, error
        // null for the full 12 min driver poll — the 30 min job cap
        // was the only bound and nothing logged where preparation
        // stopped). The runner must answer `ready` within
        // READY_TIMEOUT_MS of engine creation, and during
        // preparation (progress < 25, i.e. model download) the
        // stage/progress must change at least every STALL_TIMEOUT_MS
        // — otherwise the record settles FAILED with a named error
        // instead of hanging silently. Transcription and burn report
        // progress through their own callbacks and are bounded by
        // JOB_TIMEOUT_MS, so the stall guard is preparation-only.
        private const val READY_TIMEOUT_MS = 120_000L
        private const val STALL_TIMEOUT_MS = 6 * 60_000L
        private const val WATCHDOG_TICK_MS = 30_000L

        private const val ENGINE_START_ERROR =
            "Caption job could not start. Your original video is kept."
        private const val PREPARE_STALL_ERROR =
            "Speech model preparation stalled. Check your connection and retry."

        // One group for the process: spawned engines share the loaded
        // Dart snapshot and native libraries with each other.
        @Volatile
        private var engineGroup: FlutterEngineGroup? = null

        private fun group(context: Context): FlutterEngineGroup =
            engineGroup ?: synchronized(this) {
                engineGroup ?: FlutterEngineGroup(context.applicationContext)
                    .also { engineGroup = it }
            }

        // One caption job at a time, process-wide (issue #182).
        // WorkManager unique work is keyed by jobId, so without this
        // lock N quick takes run N workers in parallel: N headless
        // engines, N sherpa-onnx recognizers, N MediaCodec
        // decoder+encoder pairs, and concurrent CaptionBurner passes
        // over MapRenderer's singleton bitmap cache (reset/bitmapFor
        // recycle the cached bitmap another burn may be drawing) and
        // KaraokeRenderer's shared Paints. The foreground path never
        // had this shape — Dart _captionQueue serializes its burns,
        // and MapRenderer's cache comment assumes that serialization.
        // STORYCAM-2 (SIGABRT 1.7 s after the fourth stop in 88 s,
        // three earlier jobs still in flight) is the field shape.
        // Waiting workers hold no engine and their record stays
        // QUEUED, so the job card reads "Captions queued" until the
        // lock is theirs. See docs/background-caption-jobs.md.
        private val jobMutex = Mutex()
    }

    private enum class Outcome { COMPLETED, FAILED, CANCELLED }

    // Gallery delivery (issue #284) copies the whole burned file;
    // it runs here, never on the platform/main thread that
    // dispatches method-channel calls (Stage 4 finding 2). One
    // thread per worker instance: delivery is deliver-once per
    // job, and the job mutex already serializes jobs.
    private val deliveryExecutor = Executors.newSingleThreadExecutor { r ->
        Thread(r, "GalleryDelivery").apply { isDaemon = true }
    }

    // Runner-contact tracking for the preparation watchdogs above.
    // Written on the main thread (method-call handler), read by the
    // watchdog loop on the worker thread.
    @Volatile
    private var engineStartedAtMs = 0L

    @Volatile
    private var readyAtMs = 0L

    @Volatile
    private var lastProgressChangeAtMs = 0L

    @Volatile
    private var lastStage: String? = null

    @Volatile
    private var lastProgress = 0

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
                if (isMapBurn(it)) it.mapOnly = true
                it.state = CaptionJobStore.State.CANCELLED
                it.stage = stoppedStage(it)
            }
            return Result.failure()
        }

        // Serialize jobs (issue #182, see jobMutex): wait here,
        // record still QUEUED, until every earlier job has fully
        // settled and torn its engine down. A stop while waiting
        // cancels this coroutine at the lock; stop() has already
        // marked the record CANCELLING and reconcile settles it, so
        // the CancellationException simply propagates. The terminal
        // / CANCELLING checks above are repeated after acquiring:
        // a job stopped (or settled by a duplicate run) while it
        // waited must not start an engine.
        return jobMutex.withLock {
            val current = CaptionJobStore.get(applicationContext, jobId)
                ?: return@withLock Result.failure()
            if (CaptionJobStore.State.isTerminal(current.state)) {
                return@withLock if (current.complete) {
                    Result.success()
                } else {
                    Result.failure()
                }
            }
            if (current.state == CaptionJobStore.State.CANCELLING) {
                CaptionJobStore.update(applicationContext, jobId) {
                    if (isMapBurn(it)) it.mapOnly = true
                    it.state = CaptionJobStore.State.CANCELLED
                    it.stage = stoppedStage(it)
                }
                return@withLock Result.failure()
            }

            val running = CaptionJobStore.update(applicationContext, jobId) {
                it.state = CaptionJobStore.State.RUNNING
                // Stage 4 Finding 4: a map-only job has no speech stage
                // — its first stage names the burn it is about to run,
                // so the progress notification never reads "Preparing
                // speech model" for a job with no speech stage.
                it.stage = if (it.captionsOn) {
                    "Preparing speech model"
                } else {
                    "Adding map to video"
                }
                it.progress = 0
                it.error = null
            } ?: return@withLock Result.failure()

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
            when (outcome) {
                Outcome.COMPLETED -> Result.success()
                Outcome.FAILED, Outcome.CANCELLED -> Result.failure()
            }
        }
    }

    private suspend fun runEngine(jobId: String): Outcome {
        val outcome = CompletableDeferred<Outcome>()
        var engine: FlutterEngine? = null
        var channel: MethodChannel? = null
        var captionsChannel: MethodChannel? = null
        var storageChannel: MethodChannel? = null
        try {
            withContext(Dispatchers.Main) {
                // The entrypoint library URI must be explicit
                // (issue #155 fix round 4): the 2-arg DartEntrypoint
                // sets dartEntrypointLibrary = null, so the engine
                // resolves the function in the isolate's root
                // library. In production the root library is
                // lib/main.dart, where captionJobMain lives; under
                // `flutter test integration_test/fgs_demo_test.dart`
                // the root library is the test file, which only
                // imports main.dart, so the lookup fails before any
                // runner Dart executes. The explicit URI resolves
                // identically in both.
                val bundlePath = FlutterInjector.instance().flutterLoader()
                    .findAppBundlePath()
                Log.i(
                    TAG,
                    "caption job $jobId spawning runner entrypoint " +
                        "library=package:dual_cameras_example/main.dart " +
                        "function=captionJobMain bundle=$bundlePath",
                )
                val created = group(applicationContext).createAndRunEngine(
                    applicationContext,
                    // Library-qualified entrypoint (issue #139, proof
                    // run 48299303220, Defect D): the 2-arg
                    // DartEntrypoint leaves dartEntrypointLibrary
                    // null, so the VM resolves the function in the
                    // snapshot's ROOT library only. The
                    // integration-test build's root library is the
                    // test file, not main.dart — the spawned engine
                    // was created but its Dart never ran (zero
                    // CaptionJobsDart lines; the ready watchdog
                    // fired at 120 s). Naming main.dart's library
                    // URI resolves captionJobMain in every build
                    // shape (production root is main.dart too).
                    DartExecutor.DartEntrypoint(
                        bundlePath,
                        "package:dual_cameras_example/main.dart",
                        "captionJobMain",
                    ),
                )
                engine = created
                engineStartedAtMs = System.currentTimeMillis()
                lastProgressChangeAtMs = engineStartedAtMs
                Log.i(TAG, "caption job $jobId engine created; awaiting runner ready")
                // Register both handlers before anything else, still
                // synchronously on the main thread: Dart platform
                // messages are dispatched on the main thread, so the
                // runner's first `ready` call cannot be delivered
                // until this block returns — by then the handlers
                // exist. (Registering after a suspension point would
                // reopen the ready-before-handler window and fail
                // the job with MissingPluginException.)
                val workerChannel = MethodChannel(
                    created.dartExecutor.binaryMessenger,
                    CaptionJobsChannel.NAME,
                )
                channel = workerChannel
                workerChannel.setMethodCallHandler { call, result ->
                    handleRunnerCall(jobId, call.method, call.arguments, result, outcome)
                }
                // The runner's pipeline calls extractAudio /
                // burnCaptions on the captions channel
                // (caption_pipeline.dart); the UI engine registers
                // that handler in MainActivity, but this headless
                // engine needs its own registration or every job
                // fails with MissingPluginException. Note:
                // CaptionsChannel runs its work on a plain background
                // thread that cannot be cancelled, so a grace-expiry
                // teardown will not stop an in-flight burn — it may
                // leave an orphan cache file, but the record outcome
                // written by the teardown path stays correct.
                val captions = MethodChannel(
                    created.dartExecutor.binaryMessenger,
                    CaptionsChannel.NAME,
                )
                captionsChannel = captions
                captions.setMethodCallHandler { call, result ->
                    // The channel itself goes in so burn progress
                    // can flow back to the runner while a burn runs
                    // (issue #291).
                    CaptionsChannel.handle(
                        applicationContext, call, result, captions)
                }
                // Same reasoning for the storage preflight (#153):
                // the runner's ModelManager probes free space before
                // downloading, and this headless engine needs its own
                // registration or the probe fails open (no preflight
                // in background jobs).
                val storage = MethodChannel(
                    created.dartExecutor.binaryMessenger,
                    StorageChannel.NAME,
                )
                storageChannel = storage
                storage.setMethodCallHandler { call, result ->
                    StorageChannel.handle(call, result)
                }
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
                CaptionJobScheduler.registerEngineCancel(jobId) {
                    Handler(Looper.getMainLooper()).post {
                        workerChannel.invokeMethod("cancel", null)
                    }
                }
            }
            // Watchdog loop: settle on the runner's terminal call,
            // the preparation watchdogs, or the whole-job cap —
            // whichever comes first. A runner that never sends a
            // terminal call (entrypoint error before its try, a hung
            // stage, a stalled model download) settles as FAILED
            // with a named error and the finally tears the engine
            // down instead of wedging worker, engine and foreground
            // service indefinitely.
            val deadlineMs = System.currentTimeMillis() + JOB_TIMEOUT_MS
            while (true) {
                val settled = withTimeoutOrNull(WATCHDOG_TICK_MS) { outcome.await() }
                if (settled != null) return settled
                val nowMs = System.currentTimeMillis()
                if (readyAtMs == 0L && engineStartedAtMs > 0L &&
                    nowMs - engineStartedAtMs > READY_TIMEOUT_MS
                ) {
                    Log.w(
                        TAG,
                        "caption job $jobId runner never answered ready " +
                            "within ${READY_TIMEOUT_MS}ms; marking failed",
                    )
                    failWithError(jobId, ENGINE_START_ERROR)
                    return Outcome.FAILED
                }
                if (lastProgress < 25 &&
                    nowMs - lastProgressChangeAtMs > STALL_TIMEOUT_MS
                ) {
                    Log.w(
                        TAG,
                        "caption job $jobId preparation stalled at " +
                            "stage=$lastStage progress=$lastProgress for " +
                            ">${STALL_TIMEOUT_MS}ms; marking failed",
                    )
                    failWithError(jobId, PREPARE_STALL_ERROR)
                    return Outcome.FAILED
                }
                if (nowMs >= deadlineMs) {
                    Log.w(TAG, "caption job $jobId timed out; marking interrupted")
                    failInterrupted(jobId)
                    return Outcome.FAILED
                }
            }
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
                // No acknowledgement inside the grace window: settle
                // the record here. A user stop (UI Stop or the
                // notification Stop receiver) goes through
                // CaptionJobScheduler.stop, which marks the record
                // CANCELLING before cancelling the work — that marker
                // is how a user stop is told apart from a system /
                // WorkManager stop (quota, constraints), which must
                // settle as FAILED/interrupted, never as
                // CANCELLED/"Captions stopped".
                if (isUserStop(jobId)) {
                    CaptionJobStore.update(applicationContext, jobId) {
                        if (!CaptionJobStore.State.isTerminal(it.state)) {
                            // No runner ack inside the grace window:
                            // derive the map decision from the burn
                            // in flight (stage "Adding map to
                            // video" / "Stopping map burn"), since
                            // the runner never reported mapOnly.
                            if (isMapBurn(it)) it.mapOnly = true
                            it.state = CaptionJobStore.State.CANCELLED
                            it.stage = stoppedStage(it)
                        }
                    }
                    CaptionJobNotifications.cancelForeground(applicationContext, jobId)
                } else {
                    failInterrupted(jobId)
                }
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
                        captionsChannel?.setMethodCallHandler(null)
                        storageChannel?.setMethodCallHandler(null)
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
        // Every runner contact is logcat-visible, including
        // unexpected methods hitting else/notImplemented (issue
        // #155 fix round 4).
        Log.i(TAG, "caption job $jobId runner call method=$method")
        val args = arguments as? Map<*, *>
        when (method) {
            "ready" -> {
                readyAtMs = System.currentTimeMillis()
                lastProgressChangeAtMs = readyAtMs
                Log.i(TAG, "caption job $jobId runner ready")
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
                        "captionsOn" to record.captionsOn,
                        "mapManifest" to record.mapManifest,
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
                if (stage != lastStage || progress != lastProgress) {
                    lastStage = stage
                    if (progress != null) lastProgress = progress
                    lastProgressChangeAtMs = System.currentTimeMillis()
                    Log.i(
                        TAG,
                        "caption job $jobId progress stage=$stage progress=$progress",
                    )
                }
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
                    // WorkManager progress (issue #291): the same
                    // stage/progress the record carries, published
                    // on the WorkInfo — before this, the work itself
                    // reported no progress at all, only the record
                    // and the notification moved.
                    if (progress != null) {
                        setProgressAsync(
                            androidx.work.Data.Builder()
                                .putString(KEY_STAGE, updated.stage)
                                .putInt(KEY_PROGRESS, updated.progress)
                                .build(),
                        )
                    }
                }
                result.success(null)
            }
            "deliverBurned" -> {
                // Issue #284: one gallery video per take. The runner
                // burned the take's final form; deliver it by
                // replacing the raw take's gallery row (saved by
                // _stop at record time) instead of inserting a
                // second video. The record supplies the raw take's
                // path — the runner's own `mp4` argument is not
                // trusted for the row lookup, the persisted record
                // is the same source `ready` served.
                //
                // Delivery copies the whole burned file plus
                // MediaStore queries: it must NOT run in this
                // handler, which executes on the platform/main
                // thread (channel created without a task queue) —
                // a long take would block the UI thread for the
                // whole copy (ANR risk, Stage 4 finding 2). Run it
                // on the delivery executor and complete the result
                // back on the main thread, mirroring
                // CaptionsChannel's threading.
                val outputPath = args?.get("output") as? String
                val context = applicationContext
                deliveryExecutor.execute {
                    val status = try {
                        val record = CaptionJobStore.get(context, jobId)
                        if (record == null || outputPath == null) {
                            Log.e(
                                TAG,
                                "caption job $jobId deliverBurned without record/output",
                            )
                            GalleryDelivery.FAILED
                        } else {
                            GalleryDelivery.deliver(
                                context,
                                java.io.File(record.mp4),
                                java.io.File(outputPath),
                            )
                        }
                    } catch (t: Throwable) {
                        Log.e(TAG, "caption job $jobId gallery delivery threw", t)
                        GalleryDelivery.FAILED
                    }
                    Log.i(TAG, "caption job $jobId gallery delivery: $status")
                    Handler(Looper.getMainLooper()).post { result.success(status) }
                }
            }
            "complete" -> {
                val path = args?.get("path") as? String
                val noSpeech = args?.get("noSpeech") == true
                val mapOnly = args?.get("mapOnly") == true
                Log.i(TAG, "caption job $jobId complete noSpeech=$noSpeech mapOnly=$mapOnly")
                val updated = CaptionJobStore.update(applicationContext, jobId) {
                    it.state = CaptionJobStore.State.SUCCEEDED
                    it.output = path
                    it.noSpeech = noSpeech
                    it.mapOnly = mapOnly
                    it.progress = 100
                    it.error = null
                    // A map-only burn (captions off, or on with no
                    // speech) never takes the caption label
                    // (foreground parity, N-G); the runner decided
                    // noSpeech/mapOnly/output, native labels.
                    it.stage = when {
                        noSpeech -> "No speech detected"
                        mapOnly -> "Map ready"
                        else -> "Captions ready"
                    }
                }
                if (updated != null) {
                    // The succeeded outcome is durably recorded:
                    // delete the map frames dir now (Stage 4
                    // Finding 1b). Doing it here, after the store
                    // write, means no settle-failed window can
                    // strand a retry without its frames; the
                    // runner never deletes it, and the next take's
                    // sweep covers any leftover.
                    deleteMapFrames(updated)
                    CaptionJobNotifications.notifyComplete(applicationContext, updated)
                }
                result.success(null)
                outcome.complete(Outcome.COMPLETED)
            }
            "failed" -> {
                val error = args?.get("error") as? String
                // The runner's burn-phase decision (Stage 4
                // Finding 2): persist it so the stage, the
                // notification and the in-app label name the map
                // burn when a captions-on no-speech take's map
                // burn failed — captionsOn alone cannot tell that
                // from a caption failure.
                val mapOnly = args?.get("mapOnly") == true
                Log.i(TAG, "caption job $jobId failed mapOnly=$mapOnly error=$error")
                val updated = CaptionJobStore.update(applicationContext, jobId) {
                    it.state = CaptionJobStore.State.FAILED
                    it.error = error
                    it.mapOnly = mapOnly
                    it.stage = failedStage(it)
                }
                if (updated != null) {
                    CaptionJobNotifications.notifyFailed(applicationContext, updated)
                }
                result.success(null)
                outcome.complete(Outcome.FAILED)
            }
            "cancelled" -> {
                if (isUserStop(jobId)) {
                    val mapOnly = args?.get("mapOnly") == true
                    CaptionJobStore.update(applicationContext, jobId) {
                        if (!CaptionJobStore.State.isTerminal(it.state)) {
                            it.state = CaptionJobStore.State.CANCELLED
                            it.mapOnly = mapOnly
                            it.stage = stoppedStage(it)
                        }
                    }
                    CaptionJobNotifications.cancelForeground(applicationContext, jobId)
                    result.success(null)
                    outcome.complete(Outcome.CANCELLED)
                } else {
                    // The runner acknowledged a `cancel` that this
                    // worker sent for a system / WorkManager stop,
                    // not a user stop: settle as interrupted so the
                    // UI offers Retry instead of claiming the user
                    // stopped it.
                    failInterrupted(jobId)
                    result.success(null)
                    outcome.complete(Outcome.FAILED)
                }
            }
            else -> result.notImplemented()
        }
    }

    /**
     * Expedited work (see CaptionJobScheduler.enqueueWork) requires
     * foreground info up front: WorkManager calls this to promote
     * the worker, including when it starts from the background on
     * API 31+, where a plain setForeground from a background-started
     * worker can be denied.
     */
    override suspend fun getForegroundInfo(): ForegroundInfo {
        val jobId = inputData.getString(KEY_JOB_ID)
        val record = jobId?.let { CaptionJobStore.get(applicationContext, it) }
        if (record != null) return foregroundInfo(record)
        // The record vanished (store reset): doWork will fail the
        // job as unknown, but WorkManager still needs foreground
        // info to start the expedited worker.
        val now = System.currentTimeMillis()
        return foregroundInfo(
            CaptionJobStore.Record(
                id = jobId ?: "",
                mp4 = "",
                language = "",
                state = CaptionJobStore.State.RUNNING,
                stage = "Preparing speech model",
                progress = 0,
                output = null,
                error = null,
                noSpeech = false,
                createdAt = now,
                updatedAt = now,
            ),
        )
    }

    /**
     * True when the user stopped this job. Every user stop path
     * (UI Stop, notification Stop receiver) goes through
     * CaptionJobScheduler.stop, which marks the record CANCELLING
     * before signalling the runner and cancelling the work; a
     * system stop leaves the record RUNNING.
     */
    private fun isUserStop(jobId: String): Boolean {
        val state = CaptionJobStore.get(applicationContext, jobId)?.state
        return state == CaptionJobStore.State.CANCELLING ||
            state == CaptionJobStore.State.CANCELLED
    }

    /**
     * Settle a non-terminal record as FAILED/interrupted (timeout or
     * system stop) and post the terminal failure notification.
     * Terminal records are left untouched: a `complete` that raced
     * in keeps its outcome.
     */
    private fun failInterrupted(jobId: String) =
        failWithError(jobId, INTERRUPTED_ERROR)

    private fun failWithError(jobId: String, error: String) {
        var transitioned = false
        val updated = CaptionJobStore.update(applicationContext, jobId) {
            if (!CaptionJobStore.State.isTerminal(it.state)) {
                // Native-settled failure (timeout, system stop):
                // derive the burn decision from the last stage and
                // persist it, so the notification title keys on the
                // same decision as the stage (Stage 4 Finding 4).
                if (isMapBurn(it)) it.mapOnly = true
                it.state = CaptionJobStore.State.FAILED
                it.stage = failedStage(it)
                it.error = error
                transitioned = true
            }
        }
        if (transitioned && updated != null) {
            CaptionJobNotifications.notifyFailed(applicationContext, updated)
        }
    }

    /**
     * Terminal stage wording from the record's burn decision
     * (Stage 4 Finding 2): a map-only burn (captions off, or the
     * runner's mapOnly flag for a captions-on no-speech burn) never
     * takes the caption label.
     */
    private fun failedStage(record: CaptionJobStore.Record): String =
        if (isMapBurn(record)) {
            "Map burn failed"
        } else {
            "Captions failed"
        }

    /**
     * True when the burn in flight is (or was) map-only,
     * mirroring foreground (burn in flight + no words): captions
     * off, the runner's persisted mapOnly decision, or — for
     * native-settled outcomes the runner never reported — a last
     * stage of "Adding map to video" (the burn-start stage the
     * runner sets exactly when no words are being burned). One
     * predicate drives failed, stopping and stopped wording
     * alike (Stage 4 delta Finding 1): a captions-on no-speech
     * take reports mapOnly only on settle, so the burn in flight
     * is told from the stage — "Adding map to video", or
     * "Stopping map burn" after stop() overwrote it (a settle
     * after that overwrite was still burning the map).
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

    /**
     * Delete the manifest's frames dir after the succeeded outcome
     * is persisted (Stage 4 Finding 1b). The runner no longer
     * deletes it, so the frames outlive every path that can re-run
     * the burn. The dir comes from persisted store JSON, so
     * validate before the recursive delete (Stage 4 Finding 6):
     * only a `map_frames_*` directory directly under the app cache
     * dir is deleted; anything else is left for the Dart stale
     * sweep. Best-effort: the sweep covers a leftover from a
     * succeeded job.
     */
    private fun deleteMapFrames(record: CaptionJobStore.Record) {
        val manifest = record.mapManifest ?: return
        try {
            val dirPath = org.json.JSONObject(manifest).optString("dir")
            if (dirPath.isEmpty()) return
            val dir = java.io.File(dirPath).canonicalFile
            val cacheDir = applicationContext.cacheDir.canonicalFile
            if (dir.parentFile != cacheDir ||
                !dir.name.startsWith("map_frames_")
            ) {
                Log.w(TAG, "frames dir not deleted (validation): ${dir.path}")
                return
            }
            if (dir.exists()) {
                val deleted = dir.deleteRecursively()
                Log.i(TAG, "frames dir deleted=$deleted ${dir.path}")
            }
        } catch (t: Throwable) {
            Log.w(TAG, "map frames cleanup failed for ${record.id}", t)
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
