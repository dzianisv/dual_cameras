package com.romanslack.dual_cameras_android.pipeline

import android.Manifest
import android.media.AudioFormat
import android.media.AudioRecord
import android.media.MediaCodec
import android.media.MediaCodecInfo
import android.media.MediaFormat
import android.media.MediaRecorder
import android.util.Log
import androidx.annotation.RequiresPermission

/**
 * Mic capture ([AudioRecord]) -> AAC ([MediaCodec]) on its own thread.
 *
 * The crux is A/V sync (ARCHITECTURE.md §5): the video track is
 * stamped from System.nanoTime() minus the shared startNanos epoch,
 * so the audio PTS are built on System.nanoTime() too — NOT on
 * AudioRecord.getTimestamp. Issue #302 killed the timestamp-based
 * schemes one by one on the emulator smoke rig:
 *  - anchor latched lazily at the first computePtsUs (pre-#302):
 *    the whole track shifted by the first-read delay (+1.87 s at
 *    the head, +2.54 s at the tail, run 52879972726);
 *  - anchor latched in begin(): head fixed (+0.45 s), but the HAL's
 *    sample clock runs ~3.7% fast against the wall clock there
 *    (24.43 s of samples inside a 23.56 s take), so frame-counting
 *    still stretched the track +1.32 s past the video (run
 *    52886629082);
 *  - re-anchoring every chunk through getTimestamp's
 *    (framePosition, nanoTime): no better (+0.82 / +1.92 s, run
 *    52892536950) — that nanoTime is the HAL's own clock domain on
 *    the emulator, not System.nanoTime's.
 * What survives every HAL is a RATE FIT: each read() return pairs
 * the cumulative frame counter with System.nanoTime(); the
 * ns-per-frame rate is fitted through the first and latest pairs,
 * and frame 0 is anchored at the epoch itself (capture starts in
 * [begin], immediately after the epoch is taken). Read latency
 * and burst delivery cancel out of the slope; on a healthy
 * device the measured rate is the nominal one and this reduces
 * to the textbook formula. And the tail is bounded by
 * construction, not by clock quality: stop() receives a PTS
 * ceiling = the last video frame RenderThread stamped (+100 ms)
 * and drops every chunk starting past it — the file can never
 * carry seconds of audio past the final picture, which is the
 * frozen tail Den reported. PTS is clamped monotonic per track.
 *
 * Setup is split in two so the epoch can be taken AFTER the expensive
 * part: [prepare] creates/configures/starts the codec and builds the
 * [AudioRecord] (no capture yet); [begin] receives the epoch, starts
 * capture and the read loop. Taking the epoch before setup offsets
 * both tracks by the setup duration (~0.5-1 s) and the first video
 * frame sits frozen for that long in players.
 */
class AudioEncoder(
    private val muxer: Muxer,
    private val sampleRate: Int = 48_000,
) {
    // Shared A/V epoch, set by begin() before capture starts.
    private var startNanos = 0L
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
    private var record: AudioRecord? = null

    @Volatile private var running = false
    private var thread: Thread? = null
    private val bufferInfo = MediaCodec.BufferInfo()
    private var lastPtsUs = -1L

    // Wall-clock rate-fit state (issue #302): (cumulative frames,
    // System.nanoTime) pairs from the first and latest read()
    // returns; their slope is the HAL's measured ns-per-frame.
    private var calFirstFrame = -1L
    private var calFirstWallNs = 0L
    private var calLastFrame = 0L
    private var calLastWallNs = 0L
    private var totalFramesRead = 0L

    // Stop ceiling (issue #302): set by stop() before the loop
    // winds down; chunks starting at/past it are dropped, so the
    // audio track never extends past the last video frame.
    @Volatile private var ptsCeilingUs = Long.MAX_VALUE

    /**
     * Expensive setup half: configure/start the codec and build the
     * [AudioRecord]. Capture does NOT start here — see [begin].
     */
    @RequiresPermission(Manifest.permission.RECORD_AUDIO)
    fun prepare() {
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
        // mid-recording recovery stays with stop()'s cross-thread
        // release, by design (see CodecGuards.SetupWatchdog).
        val setupWatchdog = CodecGuards.SetupWatchdog(
            codec, "audio encoder configure/start")
        setupWatchdog.arm()
        try {
            codec.configure(format, null, null, MediaCodec.CONFIGURE_FLAG_ENCODE)
            setupWatchdog.markProgress() // configure completed
            codec.start()
            setupWatchdog.markProgress() // start completed

            record = AudioRecord(
                MediaRecorder.AudioSource.CAMCORDER,
                sampleRate, channelConfig, audioFormat, readSize * 2,
            )
            // Capture starts in begin(), after the caller takes the
            // shared A/V epoch — not here, or the first audio PTS
            // would include the remaining setup time.
        } finally {
            setupWatchdog.disarm()
        }
    }

    /**
     * Cheap half, called immediately after the caller takes the shared
     * A/V epoch: latch it, start capture, start the read loop. The
     * first chunk's PTS is then ~0, matching the first video frame.
     */
    @RequiresPermission(Manifest.permission.RECORD_AUDIO)
    fun begin(epochNanos: Long) {
        startNanos = epochNanos
        record?.startRecording()
        running = true
        thread = Thread(::loop, "dcr-audio").apply { start() }
    }

    private fun loop() {
        val rec = record ?: return
        val pcm = ByteArray(readSize)
        while (running) {
            val read = rec.read(pcm, 0, pcm.size)
            if (read <= 0) continue
            val ptsUs = computePtsUs(framesInRead = read / 2)
            // Contain codec exceptions (issue #139): recovery from
            // a wedged dequeue is stop()'s cross-thread release,
            // which makes the blocked codec call throw here — an
            // uncaught throw on this thread crashes the app. Log
            // and exit the loop quietly instead; the recording
            // ends, the app does not.
            try {
                // ptsUs < 0: the chunk starts past the stop ceiling
                // (issue #302) — drop it; the track ends at the
                // last video frame instead of running past it.
                if (ptsUs >= 0) {
                    queueInput(pcm, read, ptsUs, endOfStream = false)
                    drain()
                }
            } catch (t: Throwable) {
                Log.e(TAG, "audio codec failed; ending audio loop", t)
                return
            }
        }
        // Flush EOS.
        try {
            val eosPts = computePtsUs(0)
            queueInput(pcm, 0,
                if (eosPts >= 0) eosPts else lastPtsUs.coerceAtLeast(0),
                endOfStream = true)
            drain()
        } catch (t: Throwable) {
            Log.e(TAG, "audio codec failed on EOS flush; ending audio loop", t)
        }
    }

    private fun computePtsUs(framesInRead: Int): Long {
        val chunkStartFrame = totalFramesRead
        totalFramesRead += framesInRead
        if (calFirstFrame < 0) {
            calFirstFrame = totalFramesRead
            calFirstWallNs = System.nanoTime()
        }
        calLastFrame = totalFramesRead
        calLastWallNs = System.nanoTime()
        val windowNs = calLastWallNs - calFirstWallNs
        val windowFrames = calLastFrame - calFirstFrame
        // Rate from the fitted slope once the window is usable;
        // nominal until then (the first chunks span < 200 ms, so
        // the nominal-rate error there is bounded by the window).
        val rateNsPerFrame = if (windowFrames > 0 && windowNs >= 200_000_000L) {
            windowNs.toDouble() / windowFrames
        } else {
            1_000_000_000.0 / sampleRate
        }
        var ptsUs = (chunkStartFrame * rateNsPerFrame / 1000.0).toLong()
        if (ptsUs >= ptsCeilingUs) return -1
        if (ptsUs < 0) ptsUs = 0
        if (ptsUs <= lastPtsUs) ptsUs = lastPtsUs + 1
        lastPtsUs = ptsUs
        return ptsUs
    }

    private fun queueInput(pcm: ByteArray, size: Int, ptsUs: Long, endOfStream: Boolean) {
        val index = codec.dequeueInputBuffer(10_000L)
        if (index < 0) return
        val buf = codec.getInputBuffer(index) ?: return
        buf.clear()
        if (size > 0) buf.put(pcm, 0, size)
        val flags = if (endOfStream) MediaCodec.BUFFER_FLAG_END_OF_STREAM else 0
        codec.queueInputBuffer(index, 0, size, ptsUs, flags)
    }

    private fun drain() {
        while (true) {
            val index = codec.dequeueOutputBuffer(bufferInfo, 0)
            when {
                index == MediaCodec.INFO_TRY_AGAIN_LATER -> return
                index == MediaCodec.INFO_OUTPUT_FORMAT_CHANGED ->
                    muxer.addAudioTrack(codec.outputFormat)
                index >= 0 -> {
                    val buf = codec.getOutputBuffer(index)
                    if (buf != null) muxer.writeAudio(buf, bufferInfo)
                    codec.releaseOutputBuffer(index, false)
                    if (bufferInfo.flags and MediaCodec.BUFFER_FLAG_END_OF_STREAM != 0) return
                }
            }
        }
    }

    fun stop(ceilingUs: Long = Long.MAX_VALUE) {
        // Ceiling FIRST (issue #302): chunks the loop still drains
        // while winding down must already see it.
        ptsCeilingUs = ceilingUs
        running = false
        thread?.join(500)
        try {
            record?.stop()
        } catch (_: Throwable) {
        }
        record?.release()
        record = null
        try {
            codec.stop()
        } catch (_: Throwable) {
        }
        // Guarded: the setup watchdog may have force-released the
        // codec already (issue #139), and stop() must stay safe on
        // a partially-started encoder during RenderThread cleanup.
        try {
            codec.release()
        } catch (_: Throwable) {
        }
    }

    companion object {
        private const val TAG = "DualCam"
    }
}
