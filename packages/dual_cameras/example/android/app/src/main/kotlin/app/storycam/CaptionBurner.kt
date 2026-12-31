package app.storycam

import android.graphics.Bitmap
import android.graphics.Canvas
import android.media.MediaCodec
import android.media.MediaCodecInfo
import android.media.MediaExtractor
import android.media.MediaFormat
import android.media.MediaMuxer
import android.util.Log
import java.nio.ByteBuffer
import java.util.concurrent.atomic.AtomicBoolean
import java.util.concurrent.atomic.AtomicInteger
import java.util.concurrent.atomic.AtomicLong

/**
 * Burns karaoke word-highlight captions and/or the map circle (issue #49)
 * into a copy of [mp4Path] — one pass, one output file.
 *
 * Pipeline (all CPU, no GL, no ffmpeg): video track -> MediaCodec decoder
 * (byte-buffer mode, flexible YUV via getOutputImage) -> ARGB Bitmap ->
 * Canvas karaoke overlay ->
 * NV12/I420 -> MediaCodec encoder (byte-buffer mode, exact PTS) ->
 * MediaMuxer, with the original audio track passed through untouched.
 *
 * Alpha-grade: optimized for correctness, not speed. Buffers are reused
 * across frames to avoid GC churn.
 */
object CaptionBurner {
    private const val TAG = "CaptionBurner"
    private const val TIMEOUT_US = 10_000L

    /**
     * @param wordsJson JSON array of {"text","start","end"} (seconds).
     * @param mapManifestJson JSON map manifest (issue #49) — the snapshot
     *   list + per-sample mapVisible flags — or null when the map was off.
     *   One burn pass draws the map first (top-left), then the karaoke
     *   captions (lower-middle); chained burns are rejected (each pass is
     *   a full CPU decode-draw-re-encode to AVC). When [mapManifestJson]
     *   is null the existing captions-only path runs, unchanged; when
     *   [wordsJson] is "[]" it is a map-only pass.
     * @param onProgress real burn progress (issue #291): invoked with
     *   the fraction of the source timeline burned so far — the
     *   current frame's PTS over the source duration — throttled to
     *   whole-percent changes, and once with exactly 1.0 when the
     *   burn completes. Never invoked when the source carries no
     *   duration: no duration, no fabricated percent. Invoked on the
     *   burn thread; the caller marshals to wherever it needs it.
     * @return absolute path of the burned .mp4.
     */
    fun burn(
        mp4Path: String,
        wordsJson: String,
        mapManifestJson: String?,
        outPath: String,
        onProgress: ((Double) -> Unit)? = null,
    ): String {
        val words = parseWords(wordsJson)
        val mapFrames = MapRenderer.parseManifest(mapManifestJson)
        Log.i(TAG, "burning ${words.size} words" +
            (if (mapFrames == null) "" else " + ${mapFrames.size} map frames") +
            ": $mp4Path -> $outPath")
        MapRenderer.reset()

        // Cleanup handles (issue #139): codec setup now runs inside
        // the try/catch/finally below, so a setup exception (e.g. a
        // wedged configure force-released by the watchdog) releases
        // whatever was created instead of leaking it — previously
        // setup ran before the try and any throw leaked the
        // extractor/reader/codecs/muxer. Locals inside the try do
        // the work; these nullable handles exist only so finally
        // can clean up partial setup.
        var extractorToClean: MediaExtractor? = null
        var decoderToClean: MediaCodec? = null
        var encoderToClean: MediaCodec? = null
        var muxerToClean: MediaMuxer? = null
        var bitmapToClean: Bitmap? = null
        var watchdogToClean: Thread? = null
        // Hoisted so the catch below can name the mime in the stall
        // abort even when setup failed before the loop started.
        var mime = ""
        // Burn progress (issue #291): the source duration, read from
        // the track format once setup reaches it, and the last
        // whole percent reported. The frame block below is the only
        // reporter, and it runs on this thread, so plain vars do.
        var durationUs = 0L
        var lastBurnPercent = -1
        fun reportBurnProgress(ptsUs: Long) {
            if (onProgress == null || durationUs <= 0L) return
            val percent = (ptsUs * 100 / durationUs).toInt()
                .coerceIn(0, 100)
            if (percent == lastBurnPercent) return
            lastBurnPercent = percent
            if (percent % 10 == 0) {
                Log.i(TAG, "burn progress $percent%")
            }
            try {
                onProgress(percent / 100.0)
            } catch (_: Throwable) {
                // A progress sink must never fail the burn.
            }
        }
        // Atomic: the watchdog thread reads the count for its stall
        // message while the burn loop increments it.
        val framesBurned = AtomicInteger(0)
        // Independent watchdog state (issue #139): the cooperative
        // stall checks below only run between MediaCodec calls, so a
        // dequeue wedged inside the codec HAL hangs the burn forever
        // (gate run 48248152121: one heartbeat, then 480 s of
        // silence). A separate thread watches this progress
        // timestamp — updated on decoder input-buffer grant, frame
        // burned, and encoder output progress — and force-releases
        // both codecs after 30 s without progress, which unblocks
        // the wedged dequeue with an exception so burn() can abort
        // with a legible error instead of hanging unboundedly.
        val lastProgressMs = AtomicLong(
            android.os.SystemClock.elapsedRealtime())
        val stalled = AtomicBoolean(false)
        val watchdogRunning = AtomicBoolean(true)
        fun markProgress() {
            lastProgressMs.set(android.os.SystemClock.elapsedRealtime())
        }

        try {
            val extractor = MediaExtractor().also { extractorToClean = it }
            extractor.setDataSource(mp4Path)
            val videoTrack = selectTrack(extractor, "video/")
                ?: throw IllegalArgumentException("no video track in $mp4Path")
            val srcFormat = extractor.getTrackFormat(videoTrack)
            val w = srcFormat.getInteger(MediaFormat.KEY_WIDTH)
            val h = srcFormat.getInteger(MediaFormat.KEY_HEIGHT)
            val frameRate = if (srcFormat.containsKey(MediaFormat.KEY_FRAME_RATE))
                srcFormat.getInteger(MediaFormat.KEY_FRAME_RATE) else 30
            mime = srcFormat.getString(MediaFormat.KEY_MIME)!!
            // Burn progress denominator (issue #291). Absent on
            // some containers; reportBurnProgress stays silent then.
            if (srcFormat.containsKey(MediaFormat.KEY_DURATION)) {
                durationUs = srcFormat.getLong(MediaFormat.KEY_DURATION)
            }
            Log.i(TAG, "input mime=$mime ${w}x$h fps=$frameRate")
            // Audio passthrough, extracted up-front (short clips; ~1-2 MB).
            val audioSamples = extractAudioSamples(mp4Path)

            // Create both codecs first, bounded (issue #139): a
            // creation call wedged inside the HAL has no handle to
            // release, so it runs on a worker thread with a 30 s
            // join timeout (see createCodecBounded). Then arm the
            // watchdog BEFORE configure: previously the watchdog
            // started after setup, so a wedge inside configure/start
            // hung unbounded — now it is force-released and surfaces
            // as the same stall abort as a loop wedge. Progress is
            // marked after each setup step completes.
            val decoder = createVideoDecoder(mime)
                .also { decoderToClean = it }
            Log.i(TAG, "decoder=${decoder.codecInfo.name} mime=$mime")
            val encoder = createCodecBounded(
                "encoder ${MediaFormat.MIMETYPE_VIDEO_AVC}") {
                MediaCodec.createEncoderByType(MediaFormat.MIMETYPE_VIDEO_AVC)
            }.also { encoderToClean = it }
            val colorFormat = pickColorFormat(encoder)
            val encFormat = MediaFormat.createVideoFormat(
                MediaFormat.MIMETYPE_VIDEO_AVC, w, h).apply {
                setInteger(MediaFormat.KEY_COLOR_FORMAT, colorFormat)
                setInteger(MediaFormat.KEY_BIT_RATE, (w * h * frameRate * 0.2).toInt())
                setInteger(MediaFormat.KEY_FRAME_RATE, frameRate)
                setInteger(MediaFormat.KEY_I_FRAME_INTERVAL, 1)
            }
            // Watchdog thread: daemon, stopped and joined in the finally
            // below on every exit path. On a 30 s progress stall it
            // force-releases decoder+encoder from its own thread —
            // release unblocks a wedged dequeue with an exception — and
            // the burn loop converts that into the stall abort. Release
            // races with the finally cleanup are guarded (double-release
            // caught on both sides).
            val watchdog = Thread {
                while (watchdogRunning.get()) {
                    try {
                        Thread.sleep(1_000)
                    } catch (_: InterruptedException) {
                        break
                    }
                    if (!watchdogRunning.get()) break
                    if (android.os.SystemClock.elapsedRealtime() -
                            lastProgressMs.get() >= 30_000) {
                        stalled.set(true)
                        Log.e(TAG, "watchdog: no progress in 30 s " +
                            "(mime=$mime frames=${framesBurned.get()}); " +
                            "force-releasing decoder+encoder")
                        try { decoder.release() } catch (_: Throwable) {}
                        try { encoder.release() } catch (_: Throwable) {}
                        break
                    }
                }
            }
            watchdog.isDaemon = true
            watchdog.name = "CaptionBurner-watchdog"
            markProgress()
            watchdogToClean = watchdog
            watchdog.start()

            // Byte-buffer decode (fix round 5, #155): the previous
            // ImageReader-surface loop never dequeued decoder output
            // buffers, so the decoder's output pool filled, it stopped
            // granting input buffers, and the burn wedged at frames=0
            // ("yielded no input buffer in 30 s" — emulator run
            // 48299967303; the same shape as the T2 on-device burn
            // failures). Surface mode requires dequeue+release(render)
            // per output buffer regardless. Byte-buffer mode with
            // flexible YUV output removes the surface from the path:
            // frames come from getOutputImage and every output buffer
            // is dequeued and released in the pump below.
            srcFormat.setInteger(MediaFormat.KEY_COLOR_FORMAT,
                MediaCodecInfo.CodecCapabilities.COLOR_FormatYUV420Flexible)
            decoder.configure(srcFormat, null, null, 0)
            markProgress() // decoder configure completed
            decoder.start()
            markProgress() // decoder start completed
            encoder.configure(encFormat, null, null, MediaCodec.CONFIGURE_FLAG_ENCODE)
            markProgress() // encoder configure completed
            encoder.start()
            markProgress() // encoder start completed

            val muxer = MediaMuxer(outPath, MediaMuxer.OutputFormat.MUXER_OUTPUT_MPEG_4)
                .also { muxerToClean = it }
            var videoTrackIndex = -1
            var muxerStarted = false
            val muxedAudio = mutableListOf<Pair<ByteBuffer, MediaCodec.BufferInfo>>()

            val bitmap = Bitmap.createBitmap(w, h, Bitmap.Config.ARGB_8888)
                .also { bitmapToClean = it }
            val canvas = Canvas(bitmap)
            val argb = IntArray(w * h)
            val yuv = ByteArray(w * h * 3 / 2)
            val info = MediaCodec.BufferInfo()
            // Separate BufferInfo for the decoder pump: drainEncoder
            // reuses `info`, and sharing one object between the two
            // codecs corrupts PTS/flags reads across the pump.
            val decInfo = MediaCodec.BufferInfo()
            markProgress() // muxer/bitmap setup completed

            extractor.selectTrack(videoTrack)
            var decoderInputDone = false
            var decoderOutputDone = false
            var encoderOutputDone = false
            var lastHeartbeatMs = android.os.SystemClock.elapsedRealtime()
            // The decoder must yield an input buffer within seconds of
            // start; on the emulator it never does (inputDone=false for the
            // whole 8 min poll) — spinning forever hides that wedge. Fail
            // fast with a legible error instead of hanging the burn.
            var noInputBufferSinceMs = -1L

            fun drainEncoder(endOfStream: Boolean) {
                // EOS drain contract (issue #302 §A6): loop until the
                // EOS output flag; on TRY_AGAIN_LATER never
                // markProgress (progress is encoder output only, or
                // the 30 s watchdog keeps resetting and the burn/job
                // lock hangs). 5 s without encoder output during EOS
                // drain throws, so the caller's finally releases the
                // job lock and falls back to the saved raw video.
                var lastEncoderOutputMs =
                    android.os.SystemClock.elapsedRealtime()
                while (true) {
                    val outIndex = encoder.dequeueOutputBuffer(info, TIMEOUT_US)
                    when {
                        outIndex == MediaCodec.INFO_TRY_AGAIN_LATER -> {
                            if (!endOfStream) return
                            if (stalled.get()) {
                                throw IllegalStateException(
                                    "encoder EOS drain stalled: watchdog " +
                                    "fired (frames=${framesBurned.get()})")
                            }
                            val sinceOutputMs =
                                android.os.SystemClock.elapsedRealtime() -
                                    lastEncoderOutputMs
                            if (sinceOutputMs >= 5_000) {
                                throw IllegalStateException(
                                    "encoder EOS drain: no encoder output " +
                                    "for ${sinceOutputMs}ms " +
                                    "(frames=${framesBurned.get()})")
                            }
                        }
                        outIndex == MediaCodec.INFO_OUTPUT_FORMAT_CHANGED -> {
                            if (muxerStarted) throw IllegalStateException("format changed twice")
                            videoTrackIndex = muxer.addTrack(encoder.outputFormat)
                            if (audioSamples.format != null) {
                                muxer.addTrack(audioSamples.format)
                            }
                            muxer.start()
                            muxerStarted = true
                            // Now flush the buffered audio, then keep writing video.
                            for ((buf, bi) in audioSamples.samples) {
                                muxer.writeSampleData(1, buf, bi)
                            }
                            audioSamples.samples.clear()
                        }
                        outIndex >= 0 -> {
                            lastEncoderOutputMs =
                                android.os.SystemClock.elapsedRealtime()
                            markProgress() // encoder output progress
                            if (!muxerStarted) throw IllegalStateException("no muxer track")
                            if (info.size > 0) {
                                val buf = encoder.getOutputBuffer(outIndex)!!
                                muxer.writeSampleData(videoTrackIndex, buf, info)
                            }
                            encoder.releaseOutputBuffer(outIndex, false)
                            if (info.flags and MediaCodec.BUFFER_FLAG_END_OF_STREAM != 0) {
                                encoderOutputDone = true
                                break
                            }
                        }
                    }
                }
            }

            while (!encoderOutputDone) {
                if (stalled.get()) {
                    throw IllegalStateException(
                        "decoder stalled: no progress in 30 s " +
                        "(mime=$mime frames=${framesBurned.get()})")
                }
                // Heartbeat: the loop is silent until the first frame, so
                // a stall before frame 1 is indistinguishable from slow
                // progress without it. Log at most every 10 s.
                val nowMs = android.os.SystemClock.elapsedRealtime()
                if (nowMs - lastHeartbeatMs >= 10_000) {
                    lastHeartbeatMs = nowMs
                    Log.i(TAG, "loop inputDone=$decoderInputDone " +
                        "decoderEos=$decoderOutputDone frames=$framesBurned")
                }
                // Feed the decoder.
                if (!decoderInputDone) {
                    val inIndex = decoder.dequeueInputBuffer(TIMEOUT_US)
                    if (inIndex < 0) {
                        // No input buffer yet: track how long the decoder
                        // has been wedged and fail fast instead of
                        // spinning forever (see heartbeat).
                        if (noInputBufferSinceMs < 0) {
                            noInputBufferSinceMs = nowMs
                        } else if (nowMs - noInputBufferSinceMs >= 30_000) {
                            throw IllegalStateException(
                                "decoder ${decoder.codecInfo.name} yielded " +
                                "no input buffer in 30 s (mime=$mime ${w}x$h)")
                        }
                    } else {
                        noInputBufferSinceMs = -1L
                        markProgress() // decoder input-buffer grant
                    }
                    if (inIndex >= 0) {
                        val buf = decoder.getInputBuffer(inIndex)!!
                        val n = extractor.readSampleData(buf, 0)
                        if (n < 0) {
                            decoder.queueInputBuffer(inIndex, 0, 0, 0,
                                MediaCodec.BUFFER_FLAG_END_OF_STREAM)
                            decoderInputDone = true
                            Log.i(TAG, "decoder input done")
                        } else {
                            decoder.queueInputBuffer(inIndex, 0, n,
                                extractor.sampleTime, 0)
                            extractor.advance()
                        }
                    }
                }
                // Drain decoder output (byte-buffer mode): every output
                // buffer is dequeued and released — the previous
                // surface-mode loop skipped this, which is what wedged
                // the decoder (output pool full -> no input grants).
                var drainedOutput = true
                while (drainedOutput && !decoderOutputDone) {
                    val outIndex = decoder.dequeueOutputBuffer(decInfo, TIMEOUT_US)
                    when {
                        outIndex == MediaCodec.INFO_TRY_AGAIN_LATER ->
                            drainedOutput = false
                        outIndex == MediaCodec.INFO_OUTPUT_FORMAT_CHANGED -> {
                            markProgress() // decoder output format known
                            Log.i(TAG, "decoder output format: " +
                                "${decoder.outputFormat}")
                        }
                        outIndex == MediaCodec.INFO_OUTPUT_BUFFERS_CHANGED -> {
                            // Deprecated signal; buffer access goes
                            // through getOutputImage/getOutputBuffer.
                        }
                        outIndex >= 0 -> {
                            markProgress() // decoder output progress
                            val ptsUs = decInfo.presentationTimeUs
                            val eos = decInfo.flags and
                                MediaCodec.BUFFER_FLAG_END_OF_STREAM != 0
                            // Release on every path (Stage 4 minor):
                            // the outer finally releases the output
                            // buffer even if getOutputImage or frame
                            // processing throws; the inner finally
                            // closes the image first.
                            try {
                            if (decInfo.size > 0) {
                                val frame = decoder.getOutputImage(outIndex)
                                    ?: throw IllegalStateException(
                                        "decoder ${decoder.codecInfo.name} " +
                                        "returned no output image for a " +
                                        "${decInfo.size}-byte frame " +
                                        "(mime=$mime ${w}x$h)")
                                try {
                                    val tSec = ptsUs / 1_000_000.0
                                    val burned = framesBurned.incrementAndGet()
                                    markProgress() // frame burned
                                    reportBurnProgress(ptsUs)
                                    // Progress heartbeat: the burn is two
                                    // full-frame per-pixel Kotlin loops +
                                    // software encode per frame, so a 15 s
                                    // clip takes minutes on an emulator —
                                    // log every 10th frame so a stall is
                                    // distinguishable from slow progress.
                                    if (burned % 10 == 1) {
                                        Log.i(TAG, "frame $burned t=${"%.2f".format(tSec)}")
                                    }
                                    YuvConverter.toBitmap(frame, bitmap, argb)
                                    // Issue #49: map first (top-left),
                                    // then karaoke (lower-middle, 74%
                                    // height) — one pass, no overlap.
                                    if (mapFrames != null) {
                                        MapRenderer.draw(canvas, mapFrames, tSec, w, h)
                                    }
                                    KaraokeRenderer.draw(canvas, words, tSec, w, h)
                                    ArgbToYuv.convert(bitmap, argb, yuv, colorFormat)
                                    // Retry until the encoder takes the
                                    // frame (never drop). A while loop,
                                    // not repeat+return@repeat: return@
                                    // repeat only exits the lambda, so
                                    // the loop kept queueing the same
                                    // frame ~36x (Stage 4 finding 1,
                                    // run 48310617444: 341 decoded
                                    // frames -> 12,255 encoded).
                                    var queued = false
                                    var queueAttempts = 0
                                    while (!queued && queueAttempts < 50) {
                                        queueAttempts++
                                        val encIn = encoder.dequeueInputBuffer(TIMEOUT_US)
                                        if (encIn >= 0) {
                                            val buf = encoder.getInputBuffer(encIn)!!
                                            buf.clear()
                                            buf.put(yuv)
                                            encoder.queueInputBuffer(encIn, 0,
                                                yuv.size, ptsUs, 0)
                                            queued = true
                                        } else {
                                            drainEncoder(false)
                                        }
                                    }
                                    if (!queued) throw IllegalStateException(
                                        "encoder would not take input buffer")
                                } finally {
                                    frame.close()
                                }
                            }
                            } finally {
                                decoder.releaseOutputBuffer(outIndex, false)
                            }
                            if (eos) {
                                decoderOutputDone = true
                                Log.i(TAG, "decoder EOS after $framesBurned frames")
                                // Queue encoder EOS, draining encoder
                                // output while waiting for an input
                                // buffer so the pump cannot deadlock.
                                var eosQueued = false
                                var eosAttempts = 0
                                while (!eosQueued && eosAttempts < 100) {
                                    eosAttempts++
                                    val encIn = encoder.dequeueInputBuffer(TIMEOUT_US)
                                    if (encIn >= 0) {
                                        encoder.queueInputBuffer(encIn, 0, 0, 0,
                                            MediaCodec.BUFFER_FLAG_END_OF_STREAM)
                                        eosQueued = true
                                    } else {
                                        drainEncoder(false)
                                    }
                                }
                                if (!eosQueued) throw IllegalStateException(
                                    "encoder would not take EOS")
                                drainEncoder(true)
                            }
                        }
                        else -> drainedOutput = false
                    }
                }
                drainEncoder(false)
            }
        } catch (e: Throwable) {
            // A codec exception after the watchdog fired is the
            // force-release unblocking a wedged dequeue: report the
            // stall, not the raw codec error. Any other failure
            // propagates unchanged.
            if (stalled.get()) {
                throw IllegalStateException(
                    "decoder stalled: no progress in 30 s " +
                    "(mime=$mime frames=${framesBurned.get()})", e)
            }
            throw e
        } finally {
            watchdogRunning.set(false)
            watchdogToClean?.interrupt()
            try { watchdogToClean?.join(2_000) } catch (_: Throwable) {}
            muxerToClean?.let { m ->
                try { m.stop() } catch (_: Throwable) {}
                try { m.release() } catch (_: Throwable) {}
            }
            decoderToClean?.let { d ->
                try { d.stop() } catch (_: Throwable) {}
                try { d.release() } catch (_: Throwable) {}
            }
            encoderToClean?.let { e ->
                try { e.stop() } catch (_: Throwable) {}
                try { e.release() } catch (_: Throwable) {}
            }
            try { extractorToClean?.release() } catch (_: Throwable) {}
            try { bitmapToClean?.recycle() } catch (_: Throwable) {}
            MapRenderer.reset()
        }
        // Terminal progress (issue #291): the last frame's PTS sits
        // below the duration, so report the full duration to land
        // the fraction on exactly 1.0 for a completed burn.
        reportBurnProgress(durationUs)
        Log.i(TAG, "done: $outPath ($framesBurned frames)")
        return outPath
    }

    private data class AudioPassthrough(
        val format: MediaFormat?,
        val samples: MutableList<Pair<ByteBuffer, MediaCodec.BufferInfo>>,
    )

    private fun extractAudioSamples(mp4Path: String): AudioPassthrough {
        val samples = mutableListOf<Pair<ByteBuffer, MediaCodec.BufferInfo>>()
        val extractor = MediaExtractor()
        try {
            extractor.setDataSource(mp4Path)
            val track = selectTrack(extractor, "audio/") ?: return AudioPassthrough(null, samples)
            val format = extractor.getTrackFormat(track)
            extractor.selectTrack(track)
            val info = MediaCodec.BufferInfo()
            while (true) {
                val buf = ByteBuffer.allocate(256 * 1024)
                val n = extractor.readSampleData(buf, 0)
                if (n < 0) break
                info.set(0, n, extractor.sampleTime, extractor.sampleFlags)
                val copy = ByteBuffer.allocate(n)
                buf.position(0); buf.limit(n)
                copy.put(buf); copy.flip()
                val bi = MediaCodec.BufferInfo()
                bi.set(0, n, info.presentationTimeUs, info.flags)
                samples.add(copy to bi)
                extractor.advance()
            }
            return AudioPassthrough(format, samples)
        } finally {
            extractor.release()
        }
    }

    private fun selectTrack(extractor: MediaExtractor, prefix: String): Int? {
        for (i in 0 until extractor.trackCount) {
            val mime = extractor.getTrackFormat(i).getString(MediaFormat.KEY_MIME)
            if (mime != null && mime.startsWith(prefix)) return i
        }
        return null
    }

    /**
     * Decoder for [mime]. The emulator's default AVC decoder
     * (c2.goldfish.h264.decoder) never yields an input buffer with this
     * pipeline — the burn spun with inputDone=false for 8 min — so on a
     * Goldfish decoder prefer the software decoder (c2.android.* /
     * OMX.google.*) instead. On real hardware the default decoder is
     * never Goldfish, so this changes nothing there.
     */
    /**
     * Bounded codec creation (issue #139): `createDecoderByType` /
     * `createEncoderByType` / `createByCodecName` have no codec
     * handle to release until they return, so the watchdog cannot
     * cover a creation call wedged inside the HAL. Run creation on
     * a daemon worker and join it with a 30 s timeout; on timeout
     * the caller aborts legibly instead of hanging, and the worker
     * releases the codec if creation returns late so the abandoned
     * codec does not leak. The lock makes the abandon/result race
     * exact: whichever side takes it first decides.
     */
    private fun createCodecBounded(
        what: String,
        create: () -> MediaCodec,
    ): MediaCodec {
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
        worker.name = "CaptionBurner-codec-create"
        worker.start()
        worker.join(30_000)
        synchronized(lock) {
            result?.let { return it }
            failure?.let { throw it }
            abandoned = true
        }
        throw IllegalStateException(
            "codec creation timed out after 30 s ($what)")
    }

    private fun createVideoDecoder(mime: String): MediaCodec {
        val decoder = createCodecBounded("decoder $mime") {
            MediaCodec.createDecoderByType(mime)
        }
        if (!decoder.codecInfo.name.contains("goldfish", ignoreCase = true)) {
            return decoder
        }
        decoder.release()
        val list = android.media.MediaCodecList(
            android.media.MediaCodecList.ALL_CODECS)
        for (info in list.codecInfos) {
            if (info.isEncoder || !info.supportedTypes.contains(mime)) continue
            val name = info.name
            if (name.contains("goldfish", ignoreCase = true)) continue
            if (name.contains("android", ignoreCase = true) ||
                name.contains("google", ignoreCase = true)) {
                Log.i(TAG, "goldfish decoder wedged; using $name instead")
                return createCodecBounded("decoder $name") {
                    MediaCodec.createByCodecName(name)
                }
            }
        }
        Log.w(TAG, "no software decoder for $mime; using default")
        return createCodecBounded("decoder $mime") {
            MediaCodec.createDecoderByType(mime)
        }
    }

    private fun pickColorFormat(encoder: MediaCodec): Int {
        val caps = encoder.codecInfo.getCapabilitiesForType(MediaFormat.MIMETYPE_VIDEO_AVC)
        val recognized = caps.colorFormats.filter { it in
            listOf(MediaCodecInfo.CodecCapabilities.COLOR_FormatYUV420SemiPlanar,
                MediaCodecInfo.CodecCapabilities.COLOR_FormatYUV420Planar) }
        return recognized.firstOrNull()
            ?: throw IllegalStateException("no YUV420 encoder color format")
    }

    private fun parseWords(json: String): List<KaraokeRenderer.Word> {
        // Minimal JSON parsing: [{"text":"...","start":0.0,"end":1.0}, ...]
        // (kept dependency-free; the Dart side produces this exact shape).
        val words = mutableListOf<KaraokeRenderer.Word>()
        val entry = Regex("""\{\s*"text"\s*:\s*"((?:[^"\\]|\\.)*)"\s*,\s*"start"\s*:\s*([0-9.]+)\s*,\s*"end"\s*:\s*([0-9.]+)\s*\}""")
        for (m in entry.findAll(json)) {
            val text = m.groupValues[1]
                .replace("\\\"", "\"").replace("\\\\", "\\")
            words.add(KaraokeRenderer.Word(
                text, m.groupValues[2].toDouble(), m.groupValues[3].toDouble()))
        }
        return words
    }
}

/** ARGB Bitmap -> NV12 (semi-planar) or I420 (planar) for encoder input. */
object ArgbToYuv {
    fun convert(bitmap: Bitmap, argb: IntArray, yuv: ByteArray, colorFormat: Int) {
        val w = bitmap.width
        val h = bitmap.height
        bitmap.getPixels(argb, 0, w, 0, 0, w, h)
        val ySize = w * h
        var yi = 0
        if (colorFormat == MediaCodecInfo.CodecCapabilities.COLOR_FormatYUV420SemiPlanar) {
            var uvi = ySize
            for (j in 0 until h) {
                for (i in 0 until w) {
                    val p = argb[j * w + i]
                    val r = (p shr 16) and 0xff
                    val g = (p shr 8) and 0xff
                    val b = p and 0xff
                    yuv[yi++] = ((0.299 * r + 0.587 * g + 0.114 * b).toInt()
                        .coerceIn(0, 255)).toByte()
                    if (j % 2 == 0 && i % 2 == 0) {
                        yuv[uvi++] = ((-0.169 * r - 0.331 * g + 0.5 * b + 128).toInt()
                            .coerceIn(0, 255)).toByte()
                        yuv[uvi++] = ((0.5 * r - 0.419 * g - 0.081 * b + 128).toInt()
                            .coerceIn(0, 255)).toByte()
                    }
                }
            }
        } else {
            // I420: Y, then U plane, then V plane.
            var ui = ySize
            var vi = ySize + ySize / 4
            val uRow = ByteArray(w / 2 * h / 2)
            val vRow = ByteArray(w / 2 * h / 2)
            var uvi = 0
            for (j in 0 until h) {
                for (i in 0 until w) {
                    val p = argb[j * w + i]
                    val r = (p shr 16) and 0xff
                    val g = (p shr 8) and 0xff
                    val b = p and 0xff
                    yuv[yi++] = ((0.299 * r + 0.587 * g + 0.114 * b).toInt()
                        .coerceIn(0, 255)).toByte()
                    if (j % 2 == 0 && i % 2 == 0) {
                        uRow[uvi] = ((-0.169 * r - 0.331 * g + 0.5 * b + 128).toInt()
                            .coerceIn(0, 255)).toByte()
                        vRow[uvi] = ((0.5 * r - 0.419 * g - 0.081 * b + 128).toInt()
                            .coerceIn(0, 255)).toByte()
                        uvi++
                    }
                }
            }
            uRow.copyInto(yuv, ui)
            vRow.copyInto(yuv, vi)
        }
    }
}
