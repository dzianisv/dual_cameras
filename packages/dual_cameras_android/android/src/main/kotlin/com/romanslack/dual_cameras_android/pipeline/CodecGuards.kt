package com.romanslack.dual_cameras_android.pipeline

import android.media.MediaCodec
import android.os.SystemClock
import android.util.Log
import java.util.concurrent.atomic.AtomicBoolean
import java.util.concurrent.atomic.AtomicLong

/**
 * Codec setup guards (issue #139), shared by [AudioEncoder] and
 * [VideoEncoder]. Encoder setup runs on the RenderThread handler
 * thread, so a HAL wedge inside creation/configure/start blocks the
 * render queue — and stop/release are posted to that same wedged
 * handler, leaving no recovery route. These guards bound setup the
 * same way CaptionBurner's watchdog bounds its burn loop: a legible
 * failure the caller can clean up from, instead of a silent hang.
 * (Duplicated per module by design — the example app has its own
 * copy in CaptionBurner, matching the existing watchdog precedent.)
 */
internal object CodecGuards {
    private const val TAG = "DualCam"
    private const val SETUP_STALL_MS = 30_000L

    /**
     * Bounded codec creation: `createEncoderByType` has no codec
     * handle to release until it returns, so a release-based guard
     * cannot cover a creation call wedged inside the HAL. Run
     * creation on a daemon worker and join it with a 30 s timeout;
     * on timeout the caller aborts legibly instead of hanging, and
     * the worker releases the codec if creation returns late so the
     * abandoned codec does not leak. The lock makes the
     * abandon/result race exact: whichever side takes it first
     * decides.
     */
    fun createCodecBounded(what: String, create: () -> MediaCodec): MediaCodec {
        val lock = Any()
        var result: MediaCodec? = null
        var failure: Throwable? = null
        var abandoned = false
        val worker = Thread {
            try {
                val codec = create()
                val releaseAbandoned = synchronized(lock) {
                    if (abandoned) true else { result = codec; false }
                }
                if (releaseAbandoned) {
                    try { codec.release() } catch (_: Throwable) {}
                }
            } catch (t: Throwable) {
                synchronized(lock) { failure = t }
            }
        }
        worker.isDaemon = true
        worker.name = "dcr-codec-create"
        worker.start()
        worker.join(SETUP_STALL_MS)
        synchronized(lock) {
            result?.let { return it }
            failure?.let { throw it }
            abandoned = true
        }
        throw IllegalStateException(
            "codec creation timed out after 30 s ($what)")
    }

    /**
     * Setup watchdog for one codec's configure/start sequence. Arm
     * it before `configure`, [markProgress] as each setup step
     * completes, and [disarm] once setup finishes. If no progress
     * is marked for 30 s the watchdog force-releases the codec
     * from its own thread — `release()` is valid from any codec
     * state and unblocks a wedged configure/start with an
     * exception, so setup fails legibly (and RenderThread's
     * startRecording cleanup runs) instead of wedging the render
     * queue forever. Deliberately setup-only: mid-recording
     * dequeue sites use bounded timeouts and already recover via
     * cross-thread release on stop, and force-releasing
     * mid-recording would silently destroy the recording with no
     * error channel to the UI.
     */
    class SetupWatchdog(
        private val codec: MediaCodec,
        private val what: String,
    ) {
        private val lastProgressMs = AtomicLong(SystemClock.elapsedRealtime())
        private val running = AtomicBoolean(true)

        private val thread = Thread {
            while (running.get()) {
                try {
                    Thread.sleep(1_000)
                } catch (_: InterruptedException) {
                    break
                }
                if (!running.get()) break
                if (SystemClock.elapsedRealtime() -
                        lastProgressMs.get() >= SETUP_STALL_MS) {
                    Log.e(TAG, "setup watchdog: no progress in 30 s " +
                        "($what); force-releasing codec")
                    try { codec.release() } catch (_: Throwable) {}
                    break
                }
            }
        }

        fun arm() {
            thread.isDaemon = true
            thread.name = "dcr-codec-setup-watchdog"
            markProgress()
            thread.start()
        }

        fun markProgress() {
            lastProgressMs.set(SystemClock.elapsedRealtime())
        }

        /** Stop the watchdog; safe to call more than once. */
        fun disarm() {
            running.set(false)
            thread.interrupt()
            try { thread.join(2_000) } catch (_: Throwable) {}
        }
    }
}
