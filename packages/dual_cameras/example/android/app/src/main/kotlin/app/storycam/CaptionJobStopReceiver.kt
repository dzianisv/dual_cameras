package app.storycam

import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent

/**
 * Notification Stop button for background caption jobs (issue #139).
 * Declared in the manifest with exported=false; only this app's
 * PendingIntent can reach it. Routes to the same stop path as the
 * in-app Stop button: mark cancelling, signal the live runner,
 * cancel the unique work.
 */
class CaptionJobStopReceiver : BroadcastReceiver() {
    override fun onReceive(context: Context, intent: Intent) {
        if (intent.action != CaptionJobNotifications.ACTION_STOP) return
        val jobId = intent.getStringExtra(CaptionJobNotifications.EXTRA_JOB_ID)
            ?: return
        CaptionJobScheduler.stop(context, jobId)
    }
}
