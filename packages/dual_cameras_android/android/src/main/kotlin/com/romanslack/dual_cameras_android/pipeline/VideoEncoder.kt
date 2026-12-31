package com.romanslack.dual_cameras_android.pipeline

import android.media.MediaCodec
import android.media.MediaCodecInfo
import android.media.MediaFormat
import android.os.Handler
import android.os.HandlerThread
import android.util.Log
import android.view.Surface
import java.util.concurrent.CountDownLatch

/**
 * H.264 (default) / HEVC surface-input encoder. The GL thread draws composited
 * frames onto [inputSurface] and stamps PTS via `eglPresentationTimeANDROID`;
 * output is drained on a dedicated thread and handed to the [Muxer].
 *
 * Tuned for sustained dual-cam thermal headroom (ARCHITECTURE.md §6): CBR, no
 * B-frames, 1s GOP, realtime priority. Surface-input encoders never fire
 * `onInputBufferAvailable` — we only drain output and end via
 * `signalEndOfInputStream()` (§12).
 */
class VideoEncoder(
    private val width: Int,
    private val height: Int,
    private val bitRate: Int,
    private val frameRate: Int,
    hevc: Boolean,
    private val muxer: Muxer,
) {
    private val mime =
        if (hevc) MediaFormat.MIMETYPE_VIDEO_HEVC else MediaFormat.MIMETYPE_VIDEO_AVC

    // Bounded creation (issue #139): a creation call wedged inside
    // the HAL has no handle to release, so it runs on a worker
    // thread with a 30 s join timeout instead of hanging the
    // RenderThread handler that constructs this encoder.
    private val codec: MediaCodec = CodecGuards.createCodecBounded(
        "video encoder $mime") {
        MediaCodec.createEncoderByType(mime)
    }
    val inputSurface: Surface

    // Setup watchdog (issue #139): armed in init before configure,
    // covering createInputSurface and start(); disarmed once
    // start() completes (and in release(), so a never-started
    // encoder cannot leave it running). A setup wedge is
    // force-released and surfaces as an exception RenderThread
    // cleans up from, instead of wedging its handler thread.
    private val setupWatchdog = CodecGuards.SetupWatchdog(
        codec, "video encoder configure/start")

    private val drainThread = HandlerThread("dcr-video-drain").apply { start() }
    private val handler = Handler(drainThread.looper)
    private val bufferInfo = MediaCodec.BufferInfo()

    @Volatile private var endOfStream = false
    @Volatile private var eosDrained = false

    /** Counted down when the drain loop exits (EOS flag, exception,
     *  or force-release) — teardown waits on it (issue #302 §A6). */
    val doneLatch = CountDownLatch(1)

    init {
        val format = MediaFormat.createVideoFormat(mime, width, height).apply {
            setInteger(
                MediaFormat.KEY_COLOR_FORMAT,
                MediaCodecInfo.CodecCapabilities.COLOR_FormatSurface,
            )
            setInteger(MediaFormat.KEY_BIT_RATE, bitRate)
            setInteger(MediaFormat.KEY_FRAME_RATE, frameRate)
            setInteger(MediaFormat.KEY_I_FRAME_INTERVAL, 1)
            setInteger(
                MediaFormat.KEY_BITRATE_MODE,
                MediaCodecInfo.EncoderCapabilities.BITRATE_MODE_CBR,
            )
            // SDR BT.709 limited range — tag the file so playback is correct (§principle 4).
            setInteger(MediaFormat.KEY_COLOR_STANDARD, MediaFormat.COLOR_STANDARD_BT709)
            setInteger(MediaFormat.KEY_COLOR_RANGE, MediaFormat.COLOR_RANGE_LIMITED)
            setInteger(MediaFormat.KEY_COLOR_TRANSFER, MediaFormat.COLOR_TRANSFER_SDR_VIDEO)
        }
        setupWatchdog.arm()
        try {
            codec.configure(format, null, null, MediaCodec.CONFIGURE_FLAG_ENCODE)
            setupWatchdog.markProgress() // configure completed
            inputSurface = codec.createInputSurface()
            setupWatchdog.markProgress() // input surface created
        } catch (t: Throwable) {
            // Setup failed (incl. watchdog force-release): the
            // constructor is about to throw, so nobody else can
            // reach this codec/drain thread — release them here
            // instead of leaking both.
            setupWatchdog.disarm()
            try { codec.release() } catch (_: Throwable) {}
            drainThread.quitSafely()
            throw t
        }
    }

    fun start() {
        try {
            codec.start()
            setupWatchdog.markProgress() // start completed
        } finally {
            setupWatchdog.disarm()
        }
        scheduleDrain()
    }

    private fun scheduleDrain() {
        handler.post(::drain)
    }

    private fun drain() {
        if (eosDrained) {
            doneLatch.countDown()
            return
        }
        // Containment (issue #139): recovery from a wedged dequeue
        // is release() from another thread, which makes the
        // blocked codec call throw here — an uncaught throw on
        // this HandlerThread crashes the app. Log and return
        // instead (no reschedule: the codec is gone).
        try {
            while (true) {
                val index = codec.dequeueOutputBuffer(bufferInfo, DRAIN_TIMEOUT_US)
                when {
                    index == MediaCodec.INFO_TRY_AGAIN_LATER -> {
                        // Reschedule even after EOS (issue #302 §A6):
                        // returning here without rescheduling lost EOS
                        // output that arrived later. The loop ends on
                        // the EOS flag, an exception, or force-release.
                        handler.postDelayed(::drain, 4)
                        return
                    }
                    index == MediaCodec.INFO_OUTPUT_FORMAT_CHANGED -> {
                        muxer.addVideoTrack(codec.outputFormat)
                    }
                    index >= 0 -> {
                        val buf = codec.getOutputBuffer(index)
                        if (buf != null) muxer.writeVideo(buf, bufferInfo)
                        codec.releaseOutputBuffer(index, false)
                        if (bufferInfo.flags and MediaCodec.BUFFER_FLAG_END_OF_STREAM != 0) {
                            eosDrained = true
                            doneLatch.countDown()
                            return
                        }
                    }
                }
            }
        } catch (t: Throwable) {
            Log.e(TAG, "video codec failed; ending drain", t)
            doneLatch.countDown()
        }
    }

    /** Called from the GL thread after the last frame is swapped. */
    fun signalEndOfStream() {
        endOfStream = true
        try {
            codec.signalEndOfInputStream()
        } catch (_: Throwable) {
        }
        scheduleDrain()
    }

    fun release() {
        eosDrained = true
        doneLatch.countDown()
        // Disarm first: release() is also the cleanup path for a
        // never-started encoder, whose setup watchdog is still
        // armed (issue #139).
        setupWatchdog.disarm()
        try {
            codec.stop()
        } catch (_: Throwable) {
        }
        // Guarded: the setup watchdog may have force-released the
        // codec already, and release() must stay safe on a
        // partially-started encoder during RenderThread cleanup.
        try {
            codec.release()
        } catch (_: Throwable) {
        }
        try {
            inputSurface.release()
        } catch (_: Throwable) {}
        drainThread.quitSafely()
    }

    companion object {
        private const val TAG = "DualCam"
        private const val DRAIN_TIMEOUT_US = 10_000L
    }
}
