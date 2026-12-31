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
import java.util.concurrent.Executors
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicBoolean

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

    // Per-take video evidence (issue #302 §A3 VIDEO-START + §A1
    // AUDIO-SYNC video fields), reset in startRecording, updated on
    // the GL thread in drawFrame, snapshotted at stop.
    private var videoSubmitted = 0L
    private var firstVideoPtsUs = -1L
    private var lastVideoPtsUs = -1L
    private var submittedFirst1s = 0L
    private var distinctCamTsFirst1s = 0L
    private var maxDistinctGapMsFirst1s = 0L
    private var lastDistinctCamTs = Long.MIN_VALUE
    private var lastDistinctSubmitPtsUs = -1L
    private var videoSkippedBacklog = 0L

    // Teardown runs off the GL thread (issue #302 §A6): the GL thread
    // never blocks on drain, preview continues during teardown.
    private val teardownExecutor = Executors.newSingleThreadExecutor { r ->
        Thread(r, "dcr-teardown").apply { isDaemon = true }
    }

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
            // was half-built. Catch it, reset recording/fields,
            // release the partial setup guarded, and stay
            // not-recording: a clean no-start.
            var mux: Muxer? = null
            var venc: VideoEncoder? = null
            var aenc: AudioEncoder? = null
            var encSurface: EGLSurface? = null
            try {
                val m = Muxer(outputPath, expectAudio = recordAudio)
                mux = m
                if (recordAudio) {
                    @Suppress("MissingPermission")
                    val a = AudioEncoder(m)
                    aenc = a
                    // Capture starts FIRST, in discard mode (issue
                    // #302 §A1): video-encoder setup below absorbs
                    // AudioRecord HAL start latency pre-epoch instead
                    // of it becoming a permanent audio offset.
                    a.prepare()
                }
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
                // Bounded flowing-wait (issue #302 §A1): if no
                // discard read has returned yet, wait up to 300 ms
                // before the epoch. Worst case the preview freezes
                // <=300 ms at the record press, pre-epoch, so no
                // A/V offset is created; on timeout we proceed on
                // the honest-PTS fallback, never shift to hide it.
                val flowingWaitMs = aenc?.awaitFlowing(300) ?: 0L
                // Shared A/V epoch: taken only now, with capture
                // flowing (or the wait timed out) and both encoders
                // started, so the first video frame and the first
                // retained audio frame both land at PTS ~0.
                startNanos = System.nanoTime()
                aenc?.begin(startNanos, flowingWaitMs)
                encoderSurface = encSurface
                videoEncoder = v
                audioEncoder = aenc
                muxer = m
                // Per-take evidence reset: the first-frame proof and
                // VIDEO-START stats log every take, not once per
                // process (issue #302).
                encoderFrameCount = 0
                videoSubmitted = 0
                firstVideoPtsUs = -1
                lastVideoPtsUs = -1
                submittedFirst1s = 0
                distinctCamTsFirst1s = 0
                maxDistinctGapMsFirst1s = 0
                lastDistinctCamTs = Long.MIN_VALUE
                lastDistinctSubmitPtsUs = -1
                videoSkippedBacklog = 0
                recording = true
                // Submit the current composite immediately (issue
                // #302): waiting for the next back-camera frame made
                // firstSubmitPts 82-102 ms on the emulator (gate
                // <=100 ms); the preview composite is already the
                // latest camera frame, so it is a legitimate first
                // encoder frame at PTS ~0.
                submitEncoderFrame(force = true)
            } catch (t: Throwable) {
                Log.e(TAG, "startRecording failed; recording not started", t)
                // Reset state FIRST (issue #302 Stage 4): a throw
                // from the forced first submit lands here AFTER
                // recording=true and the fields were assigned.
                // Without this reset the released objects stay
                // assigned and every later start is ignored as
                // "already recording". Serialized on this handler
                // queue, so the fields can only be this attempt's.
                recording = false
                encoderSurface = null
                videoEncoder = null
                audioEncoder = null
                muxer = null
                try { aenc?.stop() } catch (_: Throwable) {}
                try { venc?.release() } catch (_: Throwable) {}
                encSurface?.let { s ->
                    try { egl.releaseSurface(s) } catch (_: Throwable) {}
                }
                // Safe on an unstarted muxer (Muxer.stopAndRelease
                // only stops after start()).
                try { mux?.stopAndRelease() } catch (_: Throwable) {}
            }
        }
    }

    fun stopRecordingResult(done: (String) -> Unit) {
        handler.post {
            // Final frame at the stop instant (issue #302): without
            // it the last submitted frame can be ~0.5 s old under
            // backlog pacing and the video track ends short of the
            // audio track (duration diff 0.404 s, run 52903151435).
            if (recording) {
                // Guarded (issue #302 §A6, Stage 4): the final
                // frames are an optimization, never a gate on
                // completion. A throw here (EGL make-current/blit/
                // swap on a wedged surface) must not skip teardown
                // or the exactly-once done(path) in its finally —
                // done gates save-first. Each submit is guarded
                // separately so one failure still attempts the
                // duplicate, and both failures still tear down.
                try {
                    submitEncoderFrame(force = true)
                } catch (t: Throwable) {
                    Log.e(TAG, "final frame submit failed; " +
                        "continuing to teardown", t)
                }
                // Duplicate final frame 2 ms later (issue #302):
                // MediaMuxer derives the last sample's duration
                // from the previous frame interval (~0.3-0.4 s at
                // emulator frame rates), inflating video end past
                // audio end (diff 0.406 s, run 52917216756). The
                // duplicate caps the final interval at 2 ms so the
                // track ends at the stop instant.
                try {
                    submitEncoderFrame(force = true, ptsOffsetUs = 2_000L)
                } catch (t: Throwable) {
                    Log.e(TAG, "duplicate final frame submit failed; " +
                        "continuing to teardown", t)
                }
            }
            recording = false
            // Capture this recording's objects into locals first: the
            // teardown below must release THEM, never a newer
            // recording's (v0.5.2 guard; issue #302 §A6 locals rule).
            val venc = videoEncoder
            videoEncoder = null
            val encSurface = encoderSurface
            encoderSurface = null
            val mux = muxer
            muxer = null
            val aenc = audioEncoder
            audioEncoder = null
            val path = outputPath
            // Snapshot per-take video evidence on the GL thread:
            // recording=false on this same handler queue serializes
            // after the last frame draw, so these counts are final.
            val submitted = videoSubmitted
            val firstPtsUs = firstVideoPtsUs
            val lastPtsUs = lastVideoPtsUs
            val subFirst1s = submittedFirst1s
            val distinctFirst1s = distinctCamTsFirst1s
            val maxGapFirst1s = maxDistinctGapMsFirst1s
            val skippedBacklog = videoSkippedBacklog
            // Signal both EOS concurrently, non-blocking (§A6): audio
            // requestStop unblocks a parked read; video EOS starts
            // its drain-to-EOS-flag loop. The GL thread never blocks
            // on drain — teardown runs on its own executor. Each
            // signal is guarded for the same reason as the final
            // submits above: a throw must not skip teardown or
            // done(path); the teardown deadline + force-release
            // still bounds a drain that never got its signal.
            try { aenc?.requestStop() } catch (t: Throwable) {
                Log.e(TAG, "audio requestStop failed; " +
                    "continuing to teardown", t)
            }
            try { venc?.signalEndOfStream() } catch (t: Throwable) {
                Log.e(TAG, "video signalEndOfStream failed; " +
                    "continuing to teardown", t)
            }
            val doneFired = AtomicBoolean(false)
            teardownExecutor.execute {
                try {
                    // Common 2 s deadline from the stop signal for
                    // BOTH drain latches (parallel waits: each await
                    // gets only the remaining time).
                    val deadlineNanos =
                        System.nanoTime() + 2_000_000_000L
                    fun awaitLatch(latch: CountDownLatch?): Boolean {
                        if (latch == null) return true
                        val remainingMs =
                            (deadlineNanos - System.nanoTime()) / 1_000_000L
                        if (remainingMs <= 0) return latch.count == 0L
                        return try {
                            latch.await(remainingMs, TimeUnit.MILLISECONDS)
                        } catch (_: InterruptedException) {
                            latch.count == 0L
                        }
                    }
                    val audioDone = awaitLatch(aenc?.doneLatch)
                    val videoDone = awaitLatch(venc?.doneLatch)
                    val audioDrainTimeout = !audioDone
                    val videoDrainTimeout = !videoDone
                    if (!audioDone || !videoDone) {
                        Log.e(TAG, "teardown drain deadline: " +
                            "audioDone=$audioDone videoDone=$videoDone " +
                            "videoSubmitted=$submitted " +
                            "videoWritten=${mux?.writtenVideo} " +
                            "muxerDroppedVideo=${mux?.droppedVideo} " +
                            "muxerDroppedAudio=${mux?.droppedAudio}")
                    }
                    // Muxer stop only after both latches or deadline
                    // expiry; encoders released after muxer stop
                    // (force-release on timeout is this same release,
                    // cross-thread, which unblocks a wedged dequeue).
                    mux?.stopAndRelease()
                    venc?.release()
                    aenc?.release()
                    // Per-take evidence lines (issue #302 §A1/§A3),
                    // logged after drain so every field is final.
                    Log.i(TAG, "VIDEO-START firstSubmitPtsUs=$firstPtsUs " +
                        "submittedFirst1s=$subFirst1s " +
                        "distinctCamTsFirst1s=$distinctFirst1s " +
                        "maxDistinctGapMsFirst1s=$maxGapFirst1s " +
                        "writtenFirst1s=${mux?.writtenVideoFirst1s ?: 0} " +
                        "muxerDroppedVideo=${mux?.droppedVideo ?: 0} " +
                        "muxerDroppedAudio=${mux?.droppedAudio ?: 0}")
                    if (aenc != null) {
                        Log.i(TAG, "AUDIO-SYNC epochNanos=${aenc.epochNanos} " +
                            "prepareStartNanos=${aenc.prepareStartNanos} " +
                            "startRecordingReturnNanos=${aenc.startRecordingReturnNanos} " +
                            "firstReadReturnNanos=${aenc.firstReadReturnNanos} " +
                            "audioFlowingWaitMs=${aenc.audioFlowingWaitMs} " +
                            "audioLateStart=${aenc.audioLateStart} " +
                            "sampleRate=${aenc.sampleRate} " +
                            "readSizeBytes=${aenc.readSizeBytes} " +
                            "discardedFramesPreEpoch=${aenc.discardedFramesPreEpoch} " +
                            "retainedFrames=${aenc.retainedFrames} " +
                            "totalFramesRead=${aenc.totalFramesRead} " +
                            "framesInFirstRetainedRead=${aenc.framesInFirstRetainedRead} " +
                            "firstRetainedPtsUs=${aenc.firstRetainedPtsUs} " +
                            "lastReadReturnNanos=${aenc.lastReadReturnNanos} " +
                            "stopCallNanos=${aenc.stopCallNanos} " +
                            "anchorFramePosition=${aenc.anchorFramePosition} " +
                            "anchorNanos=${aenc.anchorNanos} " +
                            "anchorFrame0DeltaMs=${aenc.anchorFrame0DeltaMs} " +
                            "videoSubmitted=$submitted " +
                            "videoWritten=${mux?.writtenVideo ?: 0} " +
                            "firstVideoPtsUs=$firstPtsUs " +
                            "lastVideoPtsUs=$lastPtsUs " +
                            "muxerDroppedVideo=${mux?.droppedVideo ?: 0} " +
                            "muxerDroppedAudio=${mux?.droppedAudio ?: 0} " +
                            "clampCount=${aenc.clampCount} " +
                            "inputBufferDropped=${aenc.inputBufferDropped} " +
                            "videoSkippedBacklog=$skippedBacklog " +
                            "audioDrainTimeout=$audioDrainTimeout " +
                            "videoDrainTimeout=$videoDrainTimeout")
                    }
                    // EGL encoder surface is GL-context-owned: post
                    // its release back to the GL handler, no waiting.
                    if (encSurface != null) {
                        handler.post {
                            try { egl.releaseSurface(encSurface) }
                            catch (_: Throwable) {}
                        }
                    }
                } catch (t: Throwable) {
                    Log.e(TAG, "teardown failed; still completing stop", t)
                } finally {
                    // done(path) exactly once, always (§A6): it gates
                    // save-first, so a drain hang/timeout/exception
                    // must never skip the save.
                    if (doneFired.compareAndSet(false, true)) {
                        done(path)
                    }
                }
            }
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

        if (recording) submitEncoderFrame(force = false)
        egl.makeCurrent(bootstrapSurface!!)
    }

    /**
     * Blit the current composite to the encoder surface and stamp it
     * (GL thread only). [force] submits regardless of backlog pacing:
     * the first frame at the epoch and the final frame at stop, so
     * the video track spans the whole take.
     */
    private fun submitEncoderFrame(force: Boolean, ptsOffsetUs: Long = 0L) {
        val surface = encoderSurface ?: return
        val ptsNanos = System.nanoTime() - startNanos + ptsOffsetUs * 1000L
        val ptsUs = ptsNanos / 1000
        // Encoder backlog pacing (issue #302): if submitted frames
        // run more than MAX_ENCODER_BACKLOG ahead of encoder output
        // consumption, skip this submit (preview still draws). An
        // unbounded input-surface queue drops tail frames inside
        // the codec — smoke run 52895041502 submitted 133, wrote
        // 124, last submitted PTS 27.13 s vs file video end
        // 25.50 s. Pacing alone starved submits into 0.53-0.75 s
        // PTS gaps during encoder warmup/stalls (runs 52897801596,
        // 52903151435), so a submit is forced at least every
        // MAX_SUBMIT_GAP_US: cadence stays bounded, backlog grows
        // by at most a frame or two per stall. Skipped frames are
        // counted, never submitted, so submitted==written stays
        // measurable by the gate.
        val backlog = videoSubmitted - (muxer?.consumedVideo ?: 0L)
        val gapUs = if (lastVideoPtsUs >= 0) ptsUs - lastVideoPtsUs else 0L
        if (!force && backlog > MAX_ENCODER_BACKLOG &&
            gapUs < MAX_SUBMIT_GAP_US
        ) {
            videoSkippedBacklog++
            return
        }
        egl.makeCurrent(surface)
        compositor.blit(width, height)
        // Video + audio must share ONE clock/epoch or the muxer emits a
        // bogus duration and the tracks drift. Audio PTS is frame-count
        // from the same epoch, so the video frame uses it too (the
        // camera SurfaceTexture clock is a different base on some
        // devices — e.g. ~38h offset on Pixel 8).
        egl.setPresentationTime(surface, ptsNanos)
        egl.swapBuffers(surface)
        if (encoderFrameCount == 0L) {
            // Proof line for the first-frame freeze: this PTS
            // must be ~0-50 ms, not ~500-1000 ms.
            Log.i(TAG, "first ENCODER frame written ptsMs=${ptsNanos / 1_000_000}")
        }
        encoderFrameCount++
        // Per-take VIDEO-START evidence (issue #302 §A3): distinct
        // back-camera timestamps in the first second prove new
        // visual content reached the encoder — PTS cadence alone
        // passes on a frozen camera image because the GL loop
        // re-submits.
        videoSubmitted++
        if (firstVideoPtsUs < 0) firstVideoPtsUs = ptsUs
        lastVideoPtsUs = ptsUs
        if (ptsUs <= 1_000_000L) {
            submittedFirst1s++
            val camTs = backSt.timestamp
            if (camTs != lastDistinctCamTs) {
                distinctCamTsFirst1s++
                if (lastDistinctSubmitPtsUs >= 0) {
                    val gapMs = (ptsUs - lastDistinctSubmitPtsUs) / 1000
                    if (gapMs > maxDistinctGapMsFirst1s) {
                        maxDistinctGapMsFirst1s = gapMs
                    }
                }
                lastDistinctCamTs = camTs
                lastDistinctSubmitPtsUs = ptsUs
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
        private const val MAX_ENCODER_BACKLOG = 2L
        private const val MAX_SUBMIT_GAP_US = 400_000L
    }
}
