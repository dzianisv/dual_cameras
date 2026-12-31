package com.romanslack.dual_cameras_android.pipeline

import android.graphics.Bitmap
import android.graphics.SurfaceTexture
import android.opengl.EGLSurface
import android.opengl.GLES11Ext
import android.opengl.GLES20
import android.os.Handler
import android.os.HandlerThread
import android.os.Message
import android.util.Log
import android.view.Surface
import com.romanslack.dual_cameras_android.VideoFilter
import com.romanslack.dual_cameras_android.gl.CompositeLayout
import com.romanslack.dual_cameras_android.gl.DualCompositor
import com.romanslack.dual_cameras_android.gl.EglCore
import java.util.concurrent.CountDownLatch

/**
 * Owns the sole GL thread and EGLContext (ARCHITECTURE.md §4). Holds the two
 * camera external-OES textures, the [DualCompositor], and the consumer
 * surfaces (Flutter preview + encoder input). Composites once per back-camera
 * frame and fans out.
 */
class RenderThread(
    private val width: Int,
    private val height: Int,
    private var layout: CompositeLayout,
) {
    interface Listener {
        fun onCameraSurfaces(back: Surface, front: Surface)
    }

    private val thread = HandlerThread("dcr-gl").apply { start() }
    private val handler = Handler(thread.looper, ::handleMessage)

    private lateinit var egl: EglCore
    private var bootstrapSurface: EGLSurface? = null

    private var backTexId = 0
    private var frontTexId = 0
    private lateinit var backSt: SurfaceTexture
    private lateinit var frontSt: SurfaceTexture
    private val backMatrix = FloatArray(16)
    private val frontMatrix = FloatArray(16)

    private lateinit var compositor: DualCompositor

    private var previewSurface: EGLSurface? = null
    private var previewW = width
    private var previewH = height

    private var encoderSurface: EGLSurface? = null
    private var videoEncoder: VideoEncoder? = null
    private var audioEncoder: AudioEncoder? = null
    private var muxer: Muxer? = null
    @Volatile private var recording = false
    private var startNanos = 0L
    // PTS (ns, epoch-relative) of the most recent frame handed to
    // the encoder surface. stopRecordingResult turns it into the
    // audio stop ceiling (issue #302): the file must not carry
    // audio past the last picture.
    private var lastVideoPtsNs = 0L
    private var outputPath = ""

    @Volatile var listener: Listener? = null

    /** Reports (fps, meanCompositeMs, droppedFrames) ~twice a second. */
    var statsListener: ((Double, Double, Long) -> Unit)? = null
    private var windowStartNs = 0L
    private var windowFrames = 0
    private var windowCompositeNs = 0L
    private var droppedFrames = 0L
    private var backFrameCount = 0L
    private var frontFrameCount = 0L
    private var encoderFrameCount = 0L

    init {
        val latch = CountDownLatch(1)
        handler.post {
            bootstrap()
            latch.countDown()
        }
        latch.await()
    }

    private fun bootstrap() {
        egl = EglCore()
        bootstrapSurface = egl.createOffscreenSurface(1, 1).also { egl.makeCurrent(it) }

        backTexId = genOesTexture()
        frontTexId = genOesTexture()
        backSt = SurfaceTexture(backTexId).apply {
            setDefaultBufferSize(width, height)
            setOnFrameAvailableListener({
                if (backFrameCount == 0L) Log.i(TAG, "first BACK frame available")
                backFrameCount++
                requestDraw()
            }, handler)
        }
        frontSt = SurfaceTexture(frontTexId).apply {
            setDefaultBufferSize(width, height)
            setOnFrameAvailableListener({
                if (frontFrameCount == 0L) Log.i(TAG, "first FRONT frame available")
                frontFrameCount++
            }, handler)
        }
        compositor = DualCompositor(width, height)
        Log.i(TAG, "bootstrap done")
    }

    /**
     * Hand the two camera external-OES surfaces to the listener so it can bind
     * the cameras. Must be called *after* [listener] is set — bootstrap runs in
     * the constructor before the caller can wire the listener.
     */
    fun startCameraFeed() {
        handler.post {
            Log.i(TAG, "handing camera surfaces")
            listener?.onCameraSurfaces(Surface(backSt), Surface(frontSt))
        }
    }

    fun updateLayout(newLayout: CompositeLayout) {
        handler.post { layout = newLayout }
    }

    /** Switch the color-grade preset live (applied on the GL thread). */
    fun setFilter(filter: VideoFilter) {
        handler.post { compositor.setFilter(filter) }
    }

    /** Report a camera's real frame size so the compositor can aspect-fill. */
    fun setSourceSize(isFront: Boolean, w: Int, h: Int) {
        handler.post {
            Log.i(TAG, "source size ${if (isFront) "front" else "back"} ${w}x$h")
            // Match the texture buffer to the native frame so the camera frame
            // isn't scaled (which would distort the aspect before we crop it).
            (if (isFront) frontSt else backSt).setDefaultBufferSize(w, h)
            compositor.setSourceSize(isFront, w, h)
        }
    }

    /** Report a camera's sensor orientation so it's rotated upright. */
    fun setSourceRotation(isFront: Boolean, degrees: Int) {
        handler.post { compositor.setSourceRotation(isFront, degrees) }
    }

    /** Debug: live-tune the empirical rotation correction (degrees). */
    fun setRotationOffset(isFront: Boolean, offset: Int) {
        handler.post { compositor.setRotationOffset(isFront, offset) }
    }

    /** Debug: override a camera's source aspect (w/h); <= 0 reverts to reported. */
    fun setAspectOverride(isFront: Boolean, aspect: Float) {
        handler.post { compositor.setAspectOverride(isFront, aspect) }
    }

    /** Flutter SurfaceProducer surface for the live preview. */
    fun setPreviewSurface(surface: Surface?, w: Int, h: Int) {
        handler.post {
            previewSurface?.let { egl.releaseSurface(it) }
            previewSurface = surface?.let { egl.createWindowSurface(it) }
            previewW = w
            previewH = h
        }
    }

    fun startRecording(path: String, recordAudio: Boolean, hevc: Boolean) {
        handler.post {
            if (recording) {
                // Defensive: the Dart side already guards on isRecording, but
                // a second start must never overwrite a live encoder/muxer —
                // the first recording's file would never be finalized.
                Log.w(TAG, "startRecording ignored: already recording")
                return@post
            }
            outputPath = path
            // NOTE: startNanos (the shared A/V epoch) is deliberately NOT
            // set here. Encoder setup below runs on this GL thread and
            // takes ~0.5-1 s; an epoch taken before it makes the first
            // video frame's PTS ~1 s, so players hold that frame frozen
            // for the first second. The epoch is taken after setup,
            // just before recording flips on (see below).
            // Encoder setup failure containment (issue #139): setup
            // can now fail legibly instead of wedging (bounded
            // creation timeout, setup-watchdog force-release). A
            // throw here previously propagated out of this handler
            // post — crashing the GL thread and leaking whatever
            // was half-built. Catch it, release the partial setup
            // guarded, and stay not-recording: a clean no-start.
            // Fields are only assigned on the success path, so a
            // failed start leaves no half-live state behind.
            var mux: Muxer? = null
            var venc: VideoEncoder? = null
            var aenc: AudioEncoder? = null
            var encSurface: EGLSurface? = null
            try {
                val m = Muxer(outputPath, expectAudio = recordAudio)
                mux = m
                // Bitrate scales with canvas pixels (720p keeps its 4 Mbps;
                // 1080p ~9 Mbps, 4K ~36 Mbps) — a fixed 4 Mbps would starve 4K.
                val bitRate =
                    ((width.toLong() * height * 4_000_000L) / (1280L * 720L))
                        .coerceIn(4_000_000L, 40_000_000L).toInt()
                val v = VideoEncoder(
                    width, height,
                    bitRate = bitRate, frameRate = 30, hevc = hevc, muxer = m,
                )
                venc = v
                encSurface = egl.createWindowSurface(v.inputSurface)
                v.start()
                if (recordAudio) {
                    @Suppress("MissingPermission")
                    val a = AudioEncoder(m)
                    aenc = a
                    // Expensive half (codec configure/start, AudioRecord
                    // construction) runs BEFORE the epoch; capture itself
                    // starts in begin(), after it.
                    a.prepare()
                }
                // Shared A/V epoch: taken only now, with both encoders
                // built and started, so the first video frame and the
                // first audio chunk both land at PTS ~0 instead of
                // ~setup-duration. Moving this earlier (or moving only
                // the video side) either freezes the first frame or
                // breaks A/V sync by the setup time.
                startNanos = System.nanoTime()
                aenc?.begin(startNanos)
                encoderSurface = encSurface
                videoEncoder = v
                audioEncoder = aenc
                muxer = m
                recording = true
            } catch (t: Throwable) {
                Log.e(TAG, "startRecording failed; recording not started", t)
                try { aenc?.stop() } catch (_: Throwable) {}
                try { venc?.release() } catch (_: Throwable) {}
                encSurface?.let { s ->
                    try { egl.releaseSurface(s) } catch (_: Throwable) {}
                }
                // Safe on an unstarted muxer (Muxer.stopAndRelease
                // only stops after start()).
                try { mux?.stopAndRelease() } catch (_: Throwable) {}
                // recording stays false; fields were never assigned.
            }
        }
    }

    fun stopRecordingResult(done: (String) -> Unit) {
        handler.post {
            recording = false
            // Capture this recording's objects into locals first: the delayed
            // teardown below must release THEM, never a newer recording's.
            // A second recording started within the 150 ms flush window used
            // to get its encoder/muxer released out from under it (v0.5.2).
            val venc = videoEncoder
            videoEncoder = null
            val encSurface = encoderSurface
            encoderSurface = null
            val mux = muxer
            muxer = null
            val aenc = audioEncoder
            audioEncoder = null
            // Audio ceiling (issue #302): the last video frame's
            // PTS + 100 ms. Sound past the final picture is the
            // frozen-tail defect, whatever the clocks did.
            aenc?.stop(ceilingUs = lastVideoPtsNs / 1000 + 100_000)
            venc?.signalEndOfStream()
            val path = outputPath
            // Give the encoder a moment to flush EOS before tearing down.
            handler.postDelayed({
                venc?.release()
                encSurface?.let { egl.releaseSurface(it) }
                mux?.stopAndRelease()
                done(path)
            }, 150)
        }
    }

    /**
     * Capture a composited still (Phase 2): compose the latest frames into the
     * FBO, read it back, and JPEG-encode off the GL thread so the recording
     * cadence isn't stalled.
     */
    fun takePhoto(path: String, done: (String) -> Unit, fail: (Throwable) -> Unit) {
        handler.post {
            try {
                backSt.updateTexImage()
                backSt.getTransformMatrix(backMatrix)
                try {
                    frontSt.updateTexImage()
                    frontSt.getTransformMatrix(frontMatrix)
                } catch (_: Throwable) {
                }
                compositor.drawScene(
                    layout, backTexId, backMatrix, frontTexId, frontMatrix,
                )
                egl.makeCurrent(bootstrapSurface!!)
                val pixels = compositor.readComposite()
                val w = compositor.widthPx
                val h = compositor.heightPx
                Thread({
                    try {
                        val bmp = Bitmap.createBitmap(w, h, Bitmap.Config.ARGB_8888)
                        pixels.rewind()
                        bmp.copyPixelsFromBuffer(pixels)
                        java.io.FileOutputStream(path).use {
                            bmp.compress(Bitmap.CompressFormat.JPEG, 92, it)
                        }
                        bmp.recycle()
                        done(path)
                    } catch (t: Throwable) {
                        fail(t)
                    }
                }, "dcr-photo-encode").start()
            } catch (t: Throwable) {
                fail(t)
            }
        }
    }

    private fun reportStats(composeNs: Long) {
        windowFrames++
        windowCompositeNs += composeNs
        val now = System.nanoTime()
        if (windowStartNs == 0L) windowStartNs = now
        val elapsed = now - windowStartNs
        if (elapsed >= 500_000_000L) {
            val fps = windowFrames * 1e9 / elapsed
            val meanMs = (windowCompositeNs.toDouble() / windowFrames) / 1e6
            statsListener?.invoke(fps, meanMs, droppedFrames)
            windowStartNs = now
            windowFrames = 0
            windowCompositeNs = 0L
        }
    }

    private fun requestDraw() {
        if (handler.hasMessages(MSG_DRAW)) {
            // A draw is already queued; this back-camera frame is coalesced away.
            droppedFrames++
        } else {
            handler.sendEmptyMessage(MSG_DRAW)
        }
    }

    private fun handleMessage(msg: Message): Boolean {
        if (msg.what == MSG_DRAW) drawFrame()
        return true
    }

    private var drawCount = 0L

    private fun drawFrame() {
        if (drawCount < 3L) {
            Log.i(TAG, "drawFrame #$drawCount previewSurface=${previewSurface != null} recording=$recording")
        }
        drawCount++
        // Latest from both cameras; re-query the transform every frame (§12).
        // The back update is guarded like the front one: a frame that lands
        // after teardown (camera unbound, texture released) must drop this
        // draw, not kill the GL thread — updateTexImage() on an abandoned
        // texture throws, and an uncaught throw here is a FATAL EXCEPTION
        // on dcr-gl (smoke run 43566987624). The next draw after re-init
        // uses fresh textures.
        try {
            backSt.updateTexImage()
            backSt.getTransformMatrix(backMatrix)
        } catch (_: Throwable) {
            return
        }
        try {
            frontSt.updateTexImage()
            frontSt.getTransformMatrix(frontMatrix)
        } catch (_: Throwable) {
            // Front may not have produced a frame yet; keep last matrix.
        }

        if (statsListener != null) {
            // Debug HUD path only: glFinish to time the composite. Never done
            // when the HUD is off (ARCHITECTURE.md §10 / principle 9).
            val composeStart = System.nanoTime()
            compositor.drawScene(layout, backTexId, backMatrix, frontTexId, frontMatrix)
            GLES20.glFinish()
            reportStats(System.nanoTime() - composeStart)
        } else {
            compositor.drawScene(layout, backTexId, backMatrix, frontTexId, frontMatrix)
        }

        previewSurface?.let { surface ->
            egl.makeCurrent(surface)
            compositor.blit(previewW, previewH)
            egl.swapBuffers(surface)
            if (drawCount <= 3L) {
                val err = GLES20.glGetError()
                Log.i(TAG, "preview blit done ${previewW}x${previewH} glErr=$err")
            }
        }

        if (recording) {
            encoderSurface?.let { surface ->
                egl.makeCurrent(surface)
                compositor.blit(width, height)
                // Video + audio must share ONE clock/epoch or the muxer emits a
                // bogus duration and the tracks drift. AudioEncoder is based on
                // System.nanoTime()-startNanos, so the video frame uses the same
                // (the camera SurfaceTexture clock is a different base on some
                // devices — e.g. ~38h offset on Pixel 8).
                val ptsNanos = System.nanoTime() - startNanos
                lastVideoPtsNs = ptsNanos
                egl.setPresentationTime(surface, ptsNanos)
                egl.swapBuffers(surface)
                if (encoderFrameCount == 0L) {
                    // Proof line for the first-frame freeze: this PTS
                    // must be ~0-50 ms, not ~500-1000 ms.
                    Log.i(TAG, "first ENCODER frame written ptsMs=${ptsNanos / 1_000_000}")
                }
                encoderFrameCount++
            }
        }
        egl.makeCurrent(bootstrapSurface!!)
    }

    fun release() {
        val latch = CountDownLatch(1)
        handler.post {
            if (recording) recording = false
            audioEncoder?.stop()
            videoEncoder?.release()
            muxer?.stopAndRelease()
            previewSurface?.let { egl.releaseSurface(it) }
            encoderSurface?.let { egl.releaseSurface(it) }
            compositor.release()
            backSt.release()
            frontSt.release()
            bootstrapSurface?.let { egl.releaseSurface(it) }
            egl.release()
            latch.countDown()
        }
        latch.await()
        thread.quitSafely()
    }

    private fun genOesTexture(): Int {
        val ids = IntArray(1)
        GLES20.glGenTextures(1, ids, 0)
        val tex = ids[0]
        GLES20.glBindTexture(GLES11Ext.GL_TEXTURE_EXTERNAL_OES, tex)
        GLES20.glTexParameteri(
            GLES11Ext.GL_TEXTURE_EXTERNAL_OES,
            GLES20.GL_TEXTURE_MIN_FILTER, GLES20.GL_LINEAR,
        )
        GLES20.glTexParameteri(
            GLES11Ext.GL_TEXTURE_EXTERNAL_OES,
            GLES20.GL_TEXTURE_MAG_FILTER, GLES20.GL_LINEAR,
        )
        GLES20.glTexParameteri(
            GLES11Ext.GL_TEXTURE_EXTERNAL_OES,
            GLES20.GL_TEXTURE_WRAP_S, GLES20.GL_CLAMP_TO_EDGE,
        )
        GLES20.glTexParameteri(
            GLES11Ext.GL_TEXTURE_EXTERNAL_OES,
            GLES20.GL_TEXTURE_WRAP_T, GLES20.GL_CLAMP_TO_EDGE,
        )
        return tex
    }

    companion object {
        private const val MSG_DRAW = 1
        private const val TAG = "DualCam"
    }
}
