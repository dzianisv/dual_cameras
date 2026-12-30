package app.storycam

import android.content.Context
import android.os.Handler
import android.os.Looper
import android.util.Log
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import java.io.File
import java.util.concurrent.Executors

/**
 * `dual_cameras_example/captions` — auto-captions post-processing for the
 * example app (kept out of the dual_cameras plugin packages on purpose).
 *
 * - `extractAudio {mp4}` -> absolute path of a 16 kHz mono WAV.
 * - `burnCaptions {mp4, words, mapManifest?, outputSuffix?}` ->
 *   absolute path of the burned .mp4 (`words` = JSON array of
 *   {"text","start","end"} in seconds; `mapManifest` = issue #49
 *   map manifest JSON, or absent/null when the map was off — a
 *   map-only pass sends `words` = "[]"). While the burn runs, real
 *   progress goes back to Dart as `burnProgress {fraction}` calls
 *   on the same channel (issue #291). Lever 52: when the source
 *   carries the app's branded `StoryCam_*` name, the output derives
 *   from its stem plus `_captions`/`_map`, so the gallery copy is
 *   attributable and honestly labeled; other sources keep the
 *   legacy `cap_*_captioned.mp4` name.
 *
 * Heavy work runs on a background thread; results post back on the main
 * thread as the MethodChannel contract requires.
 */
object CaptionsChannel {
    const val NAME = "dual_cameras_example/captions"
    private const val TAG = "Captions"
    private val mainHandler = Handler(Looper.getMainLooper())

    // Extract/burn work is serialized on one thread (issue #182):
    // CaptionBurner draws through MapRenderer's singleton bitmap
    // cache and KaraokeRenderer's shared Paints, and each pass holds
    // a MediaCodec decoder+encoder pair — concurrent passes are the
    // STORYCAM-2 abort shape. CaptionJobWorker's jobMutex already
    // serializes background jobs; this executor closes the same race
    // for any caller (foreground burn, a future parallel path, an
    // orphan burn outliving its cancelled job's engine teardown).
    // A queued call simply waits; results still post on the main
    // thread. See docs/background-caption-jobs.md.
    private val pipelineExecutor = Executors.newSingleThreadExecutor { r ->
        Thread(r, "CaptionsPipeline").apply { isDaemon = true }
    }

    // Context, not Activity: the only use is cacheDir, and the
    // headless caption-job worker registers this handler on its own
    // engine with the application context (CaptionJobWorker).
    //
    // [channel] is the registration's own MethodChannel: while a
    // burn is in flight the burner reports real progress (issue
    // #291) and it goes back to Dart as `burnProgress` calls on this
    // channel. Nullable so a registration without a channel keeps
    // working — it just gets no progress callbacks.
    fun handle(
        context: Context,
        call: MethodCall,
        result: MethodChannel.Result,
        channel: MethodChannel? = null,
    ) {
        when (call.method) {
            "extractAudio" -> runBg(result) {
                val mp4 = call.argument<String>("mp4")
                    ?: throw IllegalArgumentException("mp4 required")
                val wav = File(context.cacheDir,
                    "cap_${System.nanoTime()}.wav").absolutePath
                AudioExtractor.extractToWav(mp4, wav)
                wav
            }
            "burnCaptions" -> runBg(result) {
                val mp4 = call.argument<String>("mp4")
                    ?: throw IllegalArgumentException("mp4 required")
                val words = call.argument<String>("words") ?: "[]"
                val mapManifest = call.argument<String>("mapManifest")
                val suffix = call.argument<String>("outputSuffix")
                    ?.takeIf { it == "captions" || it == "map" }
                    ?: if (words == "[]") "map" else "captions"
                val sourceStem = File(mp4).nameWithoutExtension
                val out = if (sourceStem.startsWith("StoryCam_")) {
                    uniqueFile(
                        context.cacheDir, "${sourceStem}_$suffix", ".mp4")
                } else {
                    File(context.cacheDir,
                        "cap_${System.nanoTime()}_captioned.mp4")
                }.absolutePath
                CaptionBurner.burn(mp4, words, mapManifest, out) { fraction ->
                    // Burn progress (issue #291): forward to Dart
                    // on the captions channel. Channel calls must
                    // land on the main thread; a progress failure
                    // must never fail the burn.
                    if (channel != null) {
                        mainHandler.post {
                            try {
                                channel.invokeMethod("burnProgress", fraction)
                            } catch (_: Throwable) {
                            }
                        }
                    }
                }
            }
            else -> result.notImplemented()
        }
    }

    /** First non-existing `<stem><ext>`, `<stem>_2<ext>`, ... in [dir]. */
    private fun uniqueFile(dir: File, stem: String, ext: String): File {
        var candidate = File(dir, "$stem$ext")
        var suffix = 2
        while (candidate.exists()) {
            candidate = File(dir, "${stem}_$suffix$ext")
            suffix++
        }
        return candidate
    }

    private fun runBg(
        result: MethodChannel.Result,
        block: () -> String,
    ) {
        pipelineExecutor.execute {
            try {
                val value = block()
                mainHandler.post { result.success(value) }
            } catch (t: Throwable) {
                Log.e(TAG, "captions failed", t)
                mainHandler.post { result.error("captions_failed",
                    t.message ?: t.javaClass.simpleName, null) }
            }
        }
    }
}
