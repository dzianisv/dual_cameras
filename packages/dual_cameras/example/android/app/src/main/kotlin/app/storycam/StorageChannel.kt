package app.storycam

import android.os.StatFs
import android.util.Log
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel

/**
 * `dual_cameras_example/storage` — free-space probe for the model
 * download preflight (issue #153). Registered in MainActivity and in
 * the CaptionJobWorker headless engine, so background caption jobs
 * preflight too.
 *
 * - `availableBytes {path}` -> free bytes (Long) on the volume holding
 *   `path`, via [StatFs.availableBytes] (blocks available to
 *   unprivileged apps, i.e. what a download can actually use). The
 *   Dart side treats any error as "unknown" and fails open, so a
 *   failure here never blocks a download.
 */
object StorageChannel {
    const val NAME = "dual_cameras_example/storage"
    private const val TAG = "Storage"

    fun handle(call: MethodCall, result: MethodChannel.Result) {
        when (call.method) {
            "availableBytes" -> availableBytes(call, result)
            else -> result.notImplemented()
        }
    }

    private fun availableBytes(call: MethodCall, result: MethodChannel.Result) {
        val path = call.argument<String>("path")
            ?: return result.error("BAD_ARGS", "path required", null)
        try {
            result.success(StatFs(path).availableBytes)
        } catch (t: Throwable) {
            Log.e(TAG, "availableBytes failed for $path", t)
            result.error(
                "storage_failed", t.message ?: t.javaClass.simpleName, null)
        }
    }
}
