package app.storycam

import android.content.Intent
import android.os.Bundle
import androidx.core.view.WindowCompat
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.EventChannel
import io.flutter.plugin.common.MethodChannel

class MainActivity : FlutterActivity() {
    // Issue #105: draw edge-to-edge on Android 15 (API 35) — content
    // behind the status + navigation bars. The Flutter engine already
    // defaults to edge-to-edge for targetSdk 35+, but Play Console does
    // not count the implicit default, so make it explicit here.
    // (androidx.activity's enableEdgeToEdge() does NOT apply:
    // FlutterActivity extends android.app.Activity, not
    // ComponentActivity, so use WindowCompat directly.)
    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        WindowCompat.setDecorFitsSystemWindows(window, false)
    }

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        val captionsChannel = MethodChannel(
            flutterEngine.dartExecutor.binaryMessenger,
            CaptionsChannel.NAME,
        )
        captionsChannel.setMethodCallHandler { call, result ->
            // The channel itself goes in so burn progress can flow
            // back to Dart while a burn runs (issue #291).
            CaptionsChannel.handle(
                applicationContext, call, result, captionsChannel)
        }
        MethodChannel(
            flutterEngine.dartExecutor.binaryMessenger,
            ShareChannel.NAME,
        ).setMethodCallHandler { call, result ->
            ShareChannel.handle(this, call, result)
        }
        // Background caption jobs (issue #139): the UI-side bridge.
        // The headless worker speaks the runner protocol on its own
        // engine under the same channel name (CaptionJobWorker).
        MethodChannel(
            flutterEngine.dartExecutor.binaryMessenger,
            CaptionJobsChannel.NAME,
        ).setMethodCallHandler { call, result ->
            CaptionJobsChannel.handle(this, call, result)
        }
        MethodChannel(
            flutterEngine.dartExecutor.binaryMessenger,
            ThumbnailChannel.NAME,
        ).setMethodCallHandler { call, result ->
            ThumbnailChannel.handle(call, result)
        }
        // Free-space probe for the model download preflight (#153).
        MethodChannel(
            flutterEngine.dartExecutor.binaryMessenger,
            StorageChannel.NAME,
        ).setMethodCallHandler { call, result ->
            StorageChannel.handle(call, result)
        }
        // Play in-app update, flexible only (lever 63): consent +
        // background download via UpdateChannel; install states stream
        // on the event channel.
        MethodChannel(
            flutterEngine.dartExecutor.binaryMessenger,
            UpdateChannel.NAME,
        ).setMethodCallHandler { call, result ->
            UpdateChannel.handle(this, call, result)
        }
        EventChannel(
            flutterEngine.dartExecutor.binaryMessenger,
            UpdateChannel.EVENTS_NAME,
        ).setStreamHandler(UpdateChannel.streamHandler)
        // Play install-referrer attribution (lever 73): read once by
        // Analytics on Play installs; applicationContext only, the
        // client binds to the Play Store service.
        MethodChannel(
            flutterEngine.dartExecutor.binaryMessenger,
            InstallReferrerChannel.NAME,
        ).setMethodCallHandler { call, result ->
            InstallReferrerChannel.handle(applicationContext, call, result)
        }
        // Test-only probe for the camera-flow instrumentation test
        // (issue #79, Track B step 2): MediaStore query + screenshot
        // save. No product code calls this channel.
        MethodChannel(
            flutterEngine.dartExecutor.binaryMessenger,
            GalleryProbeChannel.NAME,
        ).setMethodCallHandler { call, result ->
            GalleryProbeChannel.handle(this, call, result)
        }
    }

    // Delete system confirmation (issue #50): ShareChannel.deleteVideo
    // launches the RecoverableSecurityException confirmation via
    // startIntentSenderForResult and holds the MethodChannel.Result
    // until the user answers — forward the result so the channel can
    // complete the pending delete (or report it cancelled).
    override fun onActivityResult(
        requestCode: Int,
        resultCode: Int,
        data: Intent?,
    ) {
        super.onActivityResult(requestCode, resultCode, data)
        ShareChannel.onActivityResult(this, requestCode, resultCode)
        // Play update consent dialog (lever 63): resolves the pending
        // startFlexible result with accepted/declined/failed.
        UpdateChannel.onActivityResult(requestCode, resultCode)
    }

    override fun cleanUpFlutterEngine(flutterEngine: FlutterEngine) {
        // Lever 63: unregister the Play install-state listener and drop
        // pending update callbacks before the engine goes away.
        UpdateChannel.detach()
        // Lever 73: end any in-flight install-referrer connection and
        // drop its pending results before the engine goes away.
        InstallReferrerChannel.detach()
        super.cleanUpFlutterEngine(flutterEngine)
    }
}
