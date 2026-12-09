package app.storycam

import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.content.Context
import android.content.Intent
import android.os.Build
import androidx.core.app.NotificationCompat
import androidx.core.app.NotificationManagerCompat

/**
 * System notifications for background caption jobs (issue #139).
 *
 * Native system look only: a standard NotificationCompat progress
 * notification with a Stop action while a job runs (shown as the
 * WorkManager foreground notification), replaced by a terminal
 * notification when the job finishes. No custom layouts.
 */
object CaptionJobNotifications {
    const val CHANNEL_ID = "caption_jobs"
    private const val CHANNEL_NAME = "Adding captions"
    private const val CHANNEL_DESCRIPTION =
        "Progress while captions are added to a video in the background."

    /** Broadcast action for the notification Stop button. */
    const val ACTION_STOP = "app.storycam.action.STOP_CAPTION_JOB"
    const val EXTRA_JOB_ID = "jobId"

    // Foreground ids live in one band, terminal ids in another, so the
    // foreground-service teardown (which removes its own notification)
    // can never race away the terminal notification that replaces it.
    fun foregroundId(jobId: String): Int =
        3000 + (jobId.hashCode() and 0x3FFF)

    fun terminalId(jobId: String): Int =
        20000 + (jobId.hashCode() and 0x3FFF)

    fun ensureChannel(context: Context) {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.O) return
        val manager =
            context.getSystemService(NotificationManager::class.java) ?: return
        if (manager.getNotificationChannel(CHANNEL_ID) != null) return
        manager.createNotificationChannel(
            NotificationChannel(
                CHANNEL_ID,
                CHANNEL_NAME,
                NotificationManager.IMPORTANCE_LOW,
            ).apply { description = CHANNEL_DESCRIPTION },
        )
    }

    fun progressNotification(
        context: Context,
        record: CaptionJobStore.Record,
    ): Notification {
        ensureChannel(context)
        val progress = record.progress.coerceIn(0, 100)
        return NotificationCompat.Builder(context, CHANNEL_ID)
            .setSmallIcon(android.R.drawable.stat_sys_download)
            // Stage 4 Finding 4: a map-only job's progress
            // notification names the map burn (foreground titles it
            // "Adding map to video"), never captions — including a
            // captions-on job whose burn is map-only (stage
            // "Adding map to video") and one being stopped out of
            // that burn (stage "Stopping map burn", Stage 4 delta
            // Finding 1).
            .setContentTitle(
                if (!record.captionsOn ||
                    record.stage == "Adding map to video" ||
                    record.stage == "Stopping map burn"
                ) {
                    "Adding map to video"
                } else {
                    "Adding captions"
                }
            )
            .setContentText("${record.stage} · $progress%")
            .setProgress(100, progress, false)
            .setOngoing(true)
            .setOnlyAlertOnce(true)
            .setPriority(NotificationCompat.PRIORITY_LOW)
            .setContentIntent(openAppIntent(context, record.id))
            .addAction(0, "Stop", stopIntent(context, record.id))
            .build()
    }

    fun notifyComplete(context: Context, record: CaptionJobStore.Record) {
        ensureChannel(context)
        val (title, text) = when {
            record.noSpeech -> "No speech detected" to "Original video kept."
            // Map-only burn: no caption label (foreground parity, N-G).
            record.mapOnly -> "Map ready" to "Open StoryCam to watch or share."
            else -> "Captions ready" to "Open StoryCam to watch or share."
        }
        postTerminal(context, record, title, text,
            android.R.drawable.stat_sys_download_done)
    }

    fun notifyFailed(context: Context, record: CaptionJobStore.Record) {
        ensureChannel(context)
        postTerminal(
            context,
            record,
            // The runner's persisted burn decision (Stage 4
            // Finding 2): a captions-on no-speech take whose map
            // burn failed reads "Map burn failed", like the
            // foreground — captionsOn alone mislabeled it.
            if (record.mapOnly || !record.captionsOn) {
                "Map burn failed"
            } else {
                "Captioning failed"
            },
            "Original video kept.${record.error?.let { " $it" } ?: ""}",
            android.R.drawable.stat_notify_error,
        )
    }

    private fun postTerminal(
        context: Context,
        record: CaptionJobStore.Record,
        title: String,
        text: String,
        icon: Int,
    ) {
        val notification = NotificationCompat.Builder(context, CHANNEL_ID)
            .setSmallIcon(icon)
            .setContentTitle(title)
            .setContentText(text)
            .setStyle(NotificationCompat.BigTextStyle().bigText(text))
            .setAutoCancel(true)
            .setContentIntent(openAppIntent(context, record.id))
            .build()
        try {
            NotificationManagerCompat.from(context)
                .notify(terminalId(record.id), notification)
        } catch (t: Throwable) {
            // Notifications off (API 33+ permission denied) must never
            // fail the job: the record already carries the outcome and
            // the in-app job list shows it.
            android.util.Log.w("CaptionJobs", "terminal notify failed", t)
        }
    }

    fun cancelForeground(context: Context, jobId: String) {
        try {
            NotificationManagerCompat.from(context)
                .cancel(foregroundId(jobId))
        } catch (t: Throwable) {
            android.util.Log.w("CaptionJobs", "foreground cancel failed", t)
        }
    }

    private fun openAppIntent(context: Context, jobId: String): PendingIntent {
        val intent = Intent(context, MainActivity::class.java).apply {
            flags = Intent.FLAG_ACTIVITY_NEW_TASK or
                Intent.FLAG_ACTIVITY_CLEAR_TOP or
                Intent.FLAG_ACTIVITY_SINGLE_TOP
        }
        return PendingIntent.getActivity(
            context,
            foregroundId(jobId),
            intent,
            pendingFlags(),
        )
    }

    private fun stopIntent(context: Context, jobId: String): PendingIntent {
        val intent = Intent(context, CaptionJobStopReceiver::class.java).apply {
            action = ACTION_STOP
            putExtra(EXTRA_JOB_ID, jobId)
        }
        return PendingIntent.getBroadcast(
            context,
            foregroundId(jobId),
            intent,
            pendingFlags(),
        )
    }

    private fun pendingFlags(): Int =
        PendingIntent.FLAG_UPDATE_CURRENT or
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.M) {
                PendingIntent.FLAG_IMMUTABLE
            } else {
                0
            }
}
