package app.storycam

import android.app.Activity
import android.content.IntentSender
import android.util.Log
import com.google.android.play.core.appupdate.AppUpdateInfo
import com.google.android.play.core.appupdate.AppUpdateManager
import com.google.android.play.core.appupdate.AppUpdateManagerFactory
import com.google.android.play.core.install.InstallStateUpdatedListener
import com.google.android.play.core.install.model.ActivityResult
import com.google.android.play.core.install.model.AppUpdateType
import com.google.android.play.core.install.model.InstallStatus
import com.google.android.play.core.install.model.UpdateAvailability
import io.flutter.plugin.common.EventChannel
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel

/**
 * `dual_cameras_example/update` + `dual_cameras_example/update_state`
 * — Play in-app update, flexible flow only (lever 63, issue #139).
 * No pub dependency: one Gradle line (`com.google.android.play:
 * app-update:2.1.0`, pure Java/Kotlin AAR, no native libs) and this
 * channel, following the ShareChannel precedent (lever 53).
 *
 * - `check` -> map {availability, flexibleAllowed,
 *   availableVersionCode, stalenessDays (nullable), priority,
 *   installStatus}. The AppUpdateInfo is cached natively (it cannot
 *   cross the channel) for the following startFlexible.
 * - `startFlexible` -> "accepted" / "declined" / "failed", resolved
 *   from the activity result, not from the start call. The Dart side
 *   burns its throttle slot only on accepted/declined (the consent
 *   dialog was shown); "failed" (start returned false,
 *   SendIntentException, RESULT_IN_APP_UPDATE_FAILED, or no cached
 *   info) must not burn it.
 * - `completeUpdate` -> bool; installs a downloaded update and
 *   restarts the app.
 * - The event channel streams InstallStatus codes.
 *
 * Single-use AppUpdateInfo: the cache is invalidated before every
 * start attempt, success or failure — a retry always re-checks.
 * The install-state listener is registered before
 * startUpdateFlowForResult (and on a check that finds a download
 * already in progress, listener-only — consent was already given, so
 * no re-consent dialog), and unregistered on terminal states, on
 * EventChannel cancel, and on engine detach.
 *
 * The deprecated (info, type, activity, requestCode) overload is
 * required here: the current guide's ActivityResultLauncher variant
 * needs registerForActivityResult (ComponentActivity), and
 * MainActivity extends FlutterActivity, a plain Activity. The
 * overload still exists in app-update 2.1.0.
 */
object UpdateChannel {
    const val NAME = "dual_cameras_example/update"
    const val EVENTS_NAME = "dual_cameras_example/update_state"

    // Distinct from ShareChannel's delete-confirmation 9101.
    private const val UPDATE_REQUEST_CODE = 9102
    private const val TAG = "Update"

    private var manager: AppUpdateManager? = null
    private var cachedInfo: AppUpdateInfo? = null
    private var pendingResult: MethodChannel.Result? = null
    private var eventSink: EventChannel.EventSink? = null
    private var lastStatus: Int? = null
    private var listenerRegistered = false

    private val listener = InstallStateUpdatedListener { state ->
        lastStatus = state.installStatus()
        eventSink?.success(state.installStatus())
        if (isTerminal(state.installStatus())) {
            unregisterListener()
        }
    }

    private fun isTerminal(status: Int): Boolean =
        status == InstallStatus.DOWNLOADED ||
            status == InstallStatus.INSTALLED ||
            status == InstallStatus.FAILED ||
            status == InstallStatus.CANCELED

    private fun registerListener() {
        val mgr = manager ?: return
        if (listenerRegistered) return
        mgr.registerListener(listener)
        listenerRegistered = true
    }

    private fun unregisterListener() {
        if (!listenerRegistered) return
        manager?.unregisterListener(listener)
        listenerRegistered = false
    }

    fun handle(activity: Activity, call: MethodCall, result: MethodChannel.Result) {
        when (call.method) {
            "check" -> check(activity, result)
            "startFlexible" -> startFlexible(activity, result)
            "completeUpdate" -> completeUpdate(activity, result)
            else -> result.notImplemented()
        }
    }

    private fun managerFor(activity: Activity): AppUpdateManager {
        return manager
            ?: AppUpdateManagerFactory.create(activity.applicationContext)
                .also { manager = it }
    }

    private fun check(activity: Activity, result: MethodChannel.Result) {
        val mgr = managerFor(activity)
        mgr.appUpdateInfo
            .addOnSuccessListener { info ->
                cachedInfo = info
                lastStatus = info.installStatus()
                // A download consented in an earlier session is still
                // running: listen for DOWNLOADED, never re-consent.
                if (info.updateAvailability() ==
                    UpdateAvailability.DEVELOPER_TRIGGERED_UPDATE_IN_PROGRESS &&
                    (info.installStatus() == InstallStatus.PENDING ||
                        info.installStatus() == InstallStatus.DOWNLOADING)
                ) {
                    registerListener()
                }
                result.success(
                    mapOf(
                        "availability" to info.updateAvailability(),
                        "flexibleAllowed" to
                            info.isUpdateTypeAllowed(AppUpdateType.FLEXIBLE),
                        "availableVersionCode" to info.availableVersionCode(),
                        "stalenessDays" to info.clientVersionStalenessDays(),
                        "priority" to info.updatePriority(),
                        "installStatus" to info.installStatus(),
                    )
                )
            }
            .addOnFailureListener { error ->
                // Sideloaded / no Play Store / emulator: Dart swallows
                // this as a silent no-op.
                Log.i(TAG, "update check failed: ${error.message}")
                result.error("update_check_failed", error.message, null)
            }
    }

    private fun startFlexible(activity: Activity, result: MethodChannel.Result) {
        val mgr = managerFor(activity)
        val info = cachedInfo
        // Single-use: invalidate before the attempt, whatever happens.
        cachedInfo = null
        if (info == null) {
            // No fresh check preceded this start; Dart retries with a
            // check next launch. Not a shown prompt: "failed".
            result.success("failed")
            return
        }
        // Listener first, so DOWNLOADED cannot slip past a late
        // subscription.
        registerListener()
        val started = try {
            @Suppress("DEPRECATION")
            mgr.startUpdateFlowForResult(
                info,
                AppUpdateType.FLEXIBLE,
                activity,
                UPDATE_REQUEST_CODE,
            )
        } catch (e: IntentSender.SendIntentException) {
            Log.i(TAG, "update flow failed to start: ${e.message}")
            false
        }
        if (!started) {
            unregisterListener()
            result.success("failed")
            return
        }
        // Resolved in onActivityResult with the user's choice.
        pendingResult = result
    }

    private fun completeUpdate(activity: Activity, result: MethodChannel.Result) {
        val mgr = managerFor(activity)
        mgr.completeUpdate()
            .addOnSuccessListener { result.success(true) }
            .addOnFailureListener { error ->
                Log.i(TAG, "completeUpdate failed: ${error.message}")
                result.success(false)
            }
    }

    /**
     * Consent-dialog result for a pending startFlexible. Called from
     * MainActivity.onActivityResult. RESULT_OK = accepted (download
     * proceeds, listener stays), RESULT_CANCELED = declined (no
     * download, listener drops), RESULT_IN_APP_UPDATE_FAILED = the
     * flow never showed. Process death during the dialog never
     * reaches here and writes no throttle state on the Dart side, so
     * the next launch may prompt again — deliberate.
     */
    fun onActivityResult(requestCode: Int, resultCode: Int): Boolean {
        if (requestCode != UPDATE_REQUEST_CODE) return false
        val result = pendingResult ?: return false
        pendingResult = null
        when (resultCode) {
            Activity.RESULT_OK -> result.success("accepted")
            Activity.RESULT_CANCELED -> {
                unregisterListener()
                result.success("declined")
            }
            ActivityResult.RESULT_IN_APP_UPDATE_FAILED -> {
                unregisterListener()
                result.success("failed")
            }
            else -> {
                unregisterListener()
                result.success("failed")
            }
        }
        return true
    }

    val streamHandler = object : EventChannel.StreamHandler {
        override fun onListen(arguments: Any?, events: EventChannel.EventSink?) {
            eventSink = events
            // Replay the last known status so a DOWNLOADED that fired
            // before Dart subscribed is not lost.
            lastStatus?.let { events?.success(it) }
        }

        override fun onCancel(arguments: Any?) {
            eventSink = null
            unregisterListener()
        }
    }

    /** Engine detach: drop every callback so nothing leaks or fires
     * into a dead engine. A pending start result is abandoned (the
     * process-death semantics above). */
    fun detach() {
        unregisterListener()
        eventSink = null
        pendingResult = null
        cachedInfo = null
        lastStatus = null
    }
}
