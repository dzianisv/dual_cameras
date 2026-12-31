package com.romanslack.dual_cameras_android.pipeline

import android.Manifest
import android.media.AudioFormat
import android.media.AudioRecord
import android.media.AudioTimestamp
import android.media.MediaCodec
import android.media.MediaCodecInfo
import android.media.MediaFormat
import android.media.MediaRecorder
import android.os.Build
import android.util.Log
import androidx.annotation.RequiresPermission
import java.util.concurrent.CountDownLatch
import java.util.concurrent.TimeUnit
import kotlin.math.roundToLong

/**
 * Mic capture ([AudioRecord]) -> AAC ([MediaCodec]) on its own thread.
 *
 * A/V sync (ARCHITECTURE.md §5, issue #302 design §A1/§A2): capture
 * starts in [prepare], BEFORE the shared A/V epoch, in discard mode —
 * the read loop reads and counts frames but queues nothing to the
 * codec. Video-encoder setup time therefore absorbs AudioRecord HAL
 * start latency instead of becoming a permanent audio offset (the
 * pre-#302 anchor trusted `getTimestamp` as-is and every take's first
 * audio PTS landed 0.99–1.87 s after the epoch). [begin] receives the
 * epoch; the straddling chunk is head-trimmed by exact frame count and
 * audio PTS is pure frame-count position relative to the epoch. The
 * `getTimestamp` anchor is sampled once as a logged cross-check only —
 * it never moves PTS. If capture was not flowing by the epoch (the
 * bounded flowing-wait in RenderThread timed out), the first retained
 * chunk gets honest measured PTS (never shifted early) and the take is
 * logged `audioLateStart=true` for the smoke desync gate to judge.
 *
 * No negative PTS is generated. A computed PTS <= the previous one is
 * a bug by construction: the chunk is dropped and [clampCount]
 * increments (the old `lastPtsUs + 1` clamp compressed audio into
 * microsecond spacing and is forbidden).
 */
class AudioEncoder(
    private val muxer: Muxer,
    val sampleRate: Int = 48_000,
) {
    private val channelConfig = AudioFormat.CHANNEL_IN_MONO
    private val audioFormat = AudioFormat.ENCODING_PCM_16BIT
    private val minBuffer = AudioRecord.getMinBufferSize(sampleRate, channelConfig, audioFormat)
    private val readSize = maxOf(minBuffer, 4096)

    // Bounded creation (issue #139): a creation call wedged inside
    // the HAL has no handle to release, so it runs on a worker
    // thread with a 30 s join timeout instead of hanging the
    // RenderThread handler that constructs this encoder.
    private val codec: MediaCodec = CodecGuards.createCodecBounded(
        "audio encoder ${MediaFormat.MIMETYPE_AUDIO_AAC}") {
        MediaCodec.createEncoderByType(MediaFormat.MIMETYPE_AUDIO_AAC)
    }
    @Volatile private var record: AudioRecord? = null

    @Volatile private var running = false
    @Volatile private var stopRequested = false
    private var thread: Thread? = null
    private val bufferInfo = MediaCodec.BufferInfo()

    /** Counted down when the audio loop exits (EOS drained or failed). */
    val doneLatch = CountDownLatch(1)

    // ---- AUDIO-SYNC evidence fields (design §A1; exact names/units) ----
    @Volatile var epochNanos = 0L; private set
    @Volatile var prepareStartNanos = 0L; private set
    @Volatile var startRecordingReturnNanos = 0L; private set
    // Return of the first read that returned >0 frames (discard-mode on
    // the flowing path); 0 = no read ever returned (sentinel, not a time).
    @Volatile var firstReadReturnNanos = 0L; private set
    @Volatile var audioFlowingWaitMs = 0L; private set
    @Volatile var audioLateStart = false; private set
    val readSizeBytes: Int get() = readSize
    @Volatile var discardedFramesPreEpoch = 0L; private set
    @Volatile var retainedFrames = 0L; private set
    @Volatile var totalFramesRead = 0L; private set
    @Volatile var framesInFirstRetainedRead = 0L; private set
    @Volatile var firstRetainedPtsUs = -1L; private set
    @Volatile var lastReadReturnNanos = 0L; private set
    @Volatile var stopCallNanos = 0L; private set
    @Volatile var anchorFramePosition = -1L; private set
    @Volatile var anchorNanos = 0L; private set
    @Volatile var anchorFrame0DeltaMs = 0L; private set
    @Volatile var clampCount = 0L; private set
    @Volatile var inputBufferDropped = 0L; private set

    private var epochDecided = false
    private var basePtsUs = 0L
    private var lastPtsUs = -1L

    /**
     * Setup + capture start: configure/start the codec, build the
     * [AudioRecord], `startRecording()`, and start the discard-mode
     * read loop. Called BEFORE video-encoder setup so HAL start
     * latency is absorbed pre-epoch (design §A1). The discard loop
     * queues nothing and never drains the codec, so no AAC output
     * format can arrive pre-epoch — the audio track is added after
     * the first retained chunk, as before, and any pre-muxer-start
     * drop is caught by the muxer drop counters.
     */
    @RequiresPermission(Manifest.permission.RECORD_AUDIO)
    fun prepare() {
        prepareStartNanos = System.nanoTime()
        val format = MediaFormat.createAudioFormat(
            MediaFormat.MIMETYPE_AUDIO_AAC, sampleRate, 1,
        ).apply {
            setInteger(
                MediaFormat.KEY_AAC_PROFILE,
                MediaCodecInfo.CodecProfileLevel.AACObjectLC,
            )
            setInteger(MediaFormat.KEY_BIT_RATE, 128_000)
            setInteger(MediaFormat.KEY_MAX_INPUT_SIZE, readSize)
        }
        // Setup watchdog (issue #139): armed before configure so a
        // HAL wedge inside configure/start is force-released and
        // surfaces as a setup exception RenderThread can clean up
        // from, instead of wedging its handler thread forever.
        // Disarmed in finally once setup completes (or fails) —
        // mid-recording recovery stays with the teardown
        // cross-thread release, by design (see CodecGuards).
        val setupWatchdog = CodecGuards.SetupWatchdog(
            codec, "audio encoder configure/start")
        setupWatchdog.arm()
        try {
            codec.configure(format, null, null, MediaCodec.CONFIGURE_FLAG_ENCODE)
            setupWatchdog.markProgress() // configure completed
            codec.start()
            setupWatchdog.markProgress() // start completed

            // Buffer well above the read chunk (issue #302): with
            // readSize*2 (85 ms) the HAL buffer overran during
            // load stalls and frames vanished silently — retained
            // duration fell 0.317 s short of wall over a 27 s take
            // (run 52897801596, desync gate (b) margin 0.033 s).
            // 32 KB (~341 ms) absorbs stalls; read() still returns
            // per readSize chunk, so start latency is unchanged.
            val rec = AudioRecord(
                MediaRecorder.AudioSource.CAMCORDER,
                sampleRate, channelConfig, audioFormat,
                maxOf(readSize * 8, 32_768),
            )
            record = rec
            rec.startRecording()
            startRecordingReturnNanos = System.nanoTime()
            running = true
            thread = Thread(::loop, "dcr-audio").apply { start() }
        } finally {
            setupWatchdog.disarm()
        }
    }

    /**
     * Bounded flowing-wait (design §A1): wait up to [timeoutMs] for
     * the first discard read to return. Called on the GL handler
     * after video setup, before the epoch is taken — worst case the
     * preview freezes for the timeout at the record press, before
     * the epoch, so no A/V offset is created. Returns the wait in
     * ms (0 if capture was already flowing).
     */
    fun awaitFlowing(timeoutMs: Long): Long {
        if (firstReadReturnNanos != 0L) return 0L
        val start = System.nanoTime()
        val deadline = start + timeoutMs * 1_000_000L
        while (System.nanoTime() < deadline) {
            if (firstReadReturnNanos != 0L || stopRequested) break
            try {
                Thread.sleep(2)
            } catch (_: InterruptedException) {
                break
            }
        }
        return (System.nanoTime() - start) / 1_000_000L
    }

    /** Latch the shared A/V epoch; retained capture starts from here. */
    fun begin(epoch: Long, flowingWaitMs: Long) {
        audioFlowingWaitMs = flowingWaitMs
        epochNanos = epoch
    }

    private fun loop() {
        val rec = record
        if (rec == null) {
            doneLatch.countDown()
            return
        }
        val pcm = ByteArray(readSize)
        try {
            while (true) {
                val read = try {
                    rec.read(pcm, 0, pcm.size)
                } catch (t: Throwable) {
                    // Force-release cross-thread (teardown deadline)
                    // makes a parked read throw; that is the designed
                    // unblock, not a crash.
                    if (!stopRequested) {
                        Log.e(TAG, "audio read failed; ending audio loop", t)
                    }
                    break
                }
                val readReturn = System.nanoTime()
                if (read < 0) {
                    // Error code: while running this ends the loop to
                    // EOS (no busy-spin continue); after stop it is
                    // the expected unblock outcome.
                    if (!stopRequested) {
                        Log.e(TAG, "audio read error $read; ending audio loop")
                    }
                    break
                }
                if (read > 0) {
                    try {
                        onChunk(rec, pcm, read, readReturn)
                    } catch (t: Throwable) {
                        // Contain codec exceptions (issue #139):
                        // recovery from a wedged dequeue is the
                        // teardown cross-thread release, which makes
                        // the blocked codec call throw here — an
                        // uncaught throw on this thread crashes the
                        // app. Log and exit quietly instead.
                        Log.e(TAG, "audio codec failed; ending audio loop", t)
                        break
                    }
                }
                if (stopRequested) break
                if (!running) break
            }
            // EOS: queue end-of-stream at the final retained frame
            // count and drain until the EOS output flag — never
            // return early on TRY_AGAIN_LATER (design §A6).
            try {
                val eosPtsUs = if (firstRetainedPtsUs >= 0) {
                    basePtsUs + retainedFrames * 1_000_000L / sampleRate
                } else {
                    0L
                }
                queueInput(pcm, 0, 0, eosPtsUs, endOfStream = true)
                drain(endOfStream = true)
            } catch (t: Throwable) {
                Log.e(TAG, "audio codec failed on EOS flush; ending audio loop", t)
            }
        } finally {
            doneLatch.countDown()
        }
    }

    private fun onChunk(rec: AudioRecord, pcm: ByteArray, readBytes: Int, readReturn: Long) {
        val n = readBytes / 2 // PCM16 mono: 2 bytes per frame
        if (n <= 0) return
        totalFramesRead += n
        if (firstReadReturnNanos == 0L) firstReadReturnNanos = readReturn

        val epoch = epochNanos
        if (epoch == 0L) {
            // Discard mode: capture flowing pre-epoch, queue nothing.
            discardedFramesPreEpoch += n
            return
        }
        if (!epochDecided) {
            epochDecided = true
            // Flowing iff a discard read returned at/before the epoch.
            audioLateStart = firstReadReturnNanos > epoch
            sampleAnchor(rec, epoch)
        }
        if (readReturn <= epoch) {
            discardedFramesPreEpoch += n
            return
        }

        if (firstRetainedPtsUs < 0) {
            framesInFirstRetainedRead = n.toLong()
            if (!audioLateStart) {
                // Straddling chunk: capture interval estimated as
                // [readReturn - n/sampleRate, readReturn]; drop the
                // pre-epoch head frames exactly (design §A2).
                val captureStartEst = readReturn - n * 1_000_000_000L / sampleRate
                val preEpochFrames = ((epoch - captureStartEst).toDouble() *
                    sampleRate / 1_000_000_000.0).roundToLong()
                    .coerceIn(0L, n.toLong())
                discardedFramesPreEpoch += preEpochFrames
                val retainedHere = n - preEpochFrames
                if (retainedHere <= 0L) return // next chunk straddles again
                retainedFrames += retainedHere
                lastReadReturnNanos = readReturn
                val firstFrameNanos = captureStartEst +
                    preEpochFrames * 1_000_000_000L / sampleRate
                basePtsUs = maxOf(0L, (firstFrameNanos - epoch) / 1000)
                firstRetainedPtsUs = basePtsUs
                queueChunk(pcm, (preEpochFrames * 2).toInt(),
                    (retainedHere * 2).toInt(), basePtsUs)
            } else {
                // Fallback: honest measured PTS, never shifted early
                // (design §A1). Latest capture start consistent with
                // the first read return.
                retainedFrames += n
                lastReadReturnNanos = readReturn
                basePtsUs = maxOf(0L,
                    (readReturn - n * 1_000_000_000L / sampleRate - epoch) / 1000)
                firstRetainedPtsUs = basePtsUs
                queueChunk(pcm, 0, n * 2, basePtsUs)
            }
            return
        }

        val ptsUs = basePtsUs + retainedFrames * 1_000_000L / sampleRate
        retainedFrames += n
        lastReadReturnNanos = readReturn
        queueChunk(pcm, 0, n * 2, ptsUs)
    }

    private fun sampleAnchor(rec: AudioRecord, epoch: Long) {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.N) return
        try {
            val ts = AudioTimestamp()
            if (rec.getTimestamp(ts, AudioTimestamp.TIMEBASE_MONOTONIC) ==
                AudioRecord.SUCCESS
            ) {
                anchorFramePosition = ts.framePosition
                anchorNanos = ts.nanoTime
                val frame0Nanos = ts.nanoTime -
                    ts.framePosition * 1_000_000_000L / sampleRate
                anchorFrame0DeltaMs = (frame0Nanos - epoch) / 1_000_000L
            }
        } catch (_: Throwable) {
            // Cross-check only; a failed anchor never blocks capture.
        }
    }

    private fun queueChunk(pcm: ByteArray, offset: Int, size: Int, ptsUs: Long) {
        if (ptsUs <= lastPtsUs) {
            // Bug by construction (frame-count PTS is strictly
            // increasing): drop + count, never clamp-compress (§A2).
            clampCount++
            Log.e(TAG, "audio PTS $ptsUs <= last $lastPtsUs; dropping chunk")
            return
        }
        lastPtsUs = ptsUs
        queueInput(pcm, offset, size, ptsUs, endOfStream = false)
        drain(endOfStream = false)
    }

    private fun queueInput(
        pcm: ByteArray, offset: Int, size: Int, ptsUs: Long, endOfStream: Boolean,
    ) {
        var index = codec.dequeueInputBuffer(10_000L)
        if (index < 0 && !endOfStream) {
            // One retry after draining output; a chunk that still
            // cannot queue is counted, never silently lost.
            drain(endOfStream = false)
            index = codec.dequeueInputBuffer(10_000L)
        }
        if (index < 0) {
            inputBufferDropped++
            Log.e(TAG, "audio input buffer unavailable; dropping chunk ptsUs=$ptsUs")
            return
        }
        val buf = codec.getInputBuffer(index)
        if (buf == null) {
            inputBufferDropped++
            return
        }
        buf.clear()
        if (size > 0) buf.put(pcm, offset, size)
        val flags = if (endOfStream) MediaCodec.BUFFER_FLAG_END_OF_STREAM else 0
        codec.queueInputBuffer(index, 0, size, ptsUs, flags)
    }

    private fun drain(endOfStream: Boolean) {
        while (true) {
            val index = codec.dequeueOutputBuffer(
                bufferInfo, if (endOfStream) 10_000L else 0L)
            when {
                index == MediaCodec.INFO_TRY_AGAIN_LATER -> {
                    // EOS drain waits for the EOS flag; a wedged
                    // codec is force-released by teardown at the
                    // common deadline, which throws here (§A6).
                    if (!endOfStream) return
                }
                index == MediaCodec.INFO_OUTPUT_FORMAT_CHANGED ->
                    muxer.addAudioTrack(codec.outputFormat)
                index >= 0 -> {
                    val buf = codec.getOutputBuffer(index)
                    if (buf != null) muxer.writeAudio(buf, bufferInfo)
                    codec.releaseOutputBuffer(index, false)
                    if (bufferInfo.flags and
                        MediaCodec.BUFFER_FLAG_END_OF_STREAM != 0
                    ) {
                        return
                    }
                }
            }
        }
    }

    /**
     * Non-blocking stop signal (design §A6): `record.stop()` from the
     * calling thread unblocks a `read()` parked in the HAL — setting
     * [running] false alone does not. The loop queues any final
     * partial chunk, then EOS, drains to the EOS flag, and counts
     * down [doneLatch].
     */
    fun requestStop() {
        if (stopCallNanos == 0L) stopCallNanos = System.nanoTime()
        stopRequested = true
        running = false
        try {
            record?.stop()
        } catch (_: Throwable) {
        }
    }

    /** Force-release codec + record cross-thread (deadline path, §A6). */
    fun release() {
        try {
            record?.stop()
        } catch (_: Throwable) {
        }
        try {
            record?.release()
        } catch (_: Throwable) {
        }
        record = null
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
    }

    /** Synchronous stop for cleanup paths (failed start, release). */
    fun stop() {
        requestStop()
        try {
            doneLatch.await(2, TimeUnit.SECONDS)
        } catch (_: InterruptedException) {
        }
        release()
        try {
            thread?.join(500)
        } catch (_: InterruptedException) {
        }
    }

    companion object {
        private const val TAG = "DualCam"
    }
}
