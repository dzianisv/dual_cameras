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

/**
 * Mic capture ([AudioRecord]) -> AAC ([MediaCodec]) on its own thread.
 *
 * The crux is A/V sync (ARCHITECTURE.md §5): audio PTS is derived from
 * `AudioRecord.getTimestamp(TIMEBASE_MONOTONIC)` minus the shared startNanos
 * epoch — the SAME CLOCK_MONOTONIC base the GL thread uses to stamp video
 * frames — so the two tracks line up. PTS is clamped monotonic per track.
 *
 * Two anchor rules keep the audio on the video's clock (issue #302).
 * The anchor is first latched in [begin], before the read loop starts:
 * the pre-#302 code latched it lazily at the first computePtsUs —
 * after the first read() returned — and the whole track landed
 * shifted by the first-read delay (+1.87 s on baseline smoke run
 * 52879972726; the file's last ~2.5 s then have no video frames at
 * all, and players hold the last frame frozen — the static tail).
 * And computePtsUs RE-anchors on every chunk through the current
 * (framePosition, nanoTime) pair, so a HAL whose sample clock drifts
 * against the wall clock (the emulator's runs ~3.7% fast: 24.43 s of
 * samples inside a 23.56 s take, run 52886629082) cannot accumulate
 * that drift into the track's duration.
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

    // Anchor from the first getTimestamp(): frames -> nanoTime mapping.
    private var anchorFrames = -1L
    private var anchorNanos = 0L
    private var totalFramesRead = 0L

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
        val rec = record ?: return
        rec.startRecording()
        // Latch the (framePosition, nanoTime) anchor NOW, before the
        // read loop's first read() can delay it (issue #302 — see the
        // class doc). Bounded spin on the caller's thread: capture
        // has just started, so a healthy HAL answers within a few ms;
        // the cap only bounds a HAL that never answers, and the
        // fallback below still starts the track at ~0.
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.N) {
            val deadlineNs = System.nanoTime() + 100_000_000L
            val ts = AudioTimestamp()
            var latched = false
            while (System.nanoTime() < deadlineNs) {
                if (rec.getTimestamp(ts, AudioTimestamp.TIMEBASE_MONOTONIC) ==
                    AudioRecord.SUCCESS
                ) {
                    anchorFrames = ts.framePosition
                    anchorNanos = ts.nanoTime
                    latched = true
                    break
                }
                try {
                    Thread.sleep(2)
                } catch (_: InterruptedException) {
                    break
                }
            }
            if (!latched) {
                // Frame-count clock from now: capture started within
                // the last ~100 ms, so frame 0 maps to ~the epoch and
                // the track still starts at ~0 instead of inheriting
                // the first read's delay.
                anchorFrames = 0
                anchorNanos = System.nanoTime()
            }
        }
        running = true
        thread = Thread(::loop, "dcr-audio").apply { start() }
    }

    private fun loop() {
        val rec = record ?: return
        val pcm = ByteArray(readSize)
        while (running) {
            val read = rec.read(pcm, 0, pcm.size)
            if (read <= 0) continue
            val ptsUs = computePtsUs(rec, framesInRead = read / 2)
            // Contain codec exceptions (issue #139): recovery from
            // a wedged dequeue is stop()'s cross-thread release,
            // which makes the blocked codec call throw here — an
            // uncaught throw on this thread crashes the app. Log
            // and exit the loop quietly instead; the recording
            // ends, the app does not.
            try {
                queueInput(pcm, read, ptsUs, endOfStream = false)
                drain()
            } catch (t: Throwable) {
                Log.e(TAG, "audio codec failed; ending audio loop", t)
                return
            }
        }
        // Flush EOS.
        try {
            queueInput(pcm, 0, computePtsUs(rec, 0), endOfStream = true)
            drain()
        } catch (t: Throwable) {
            Log.e(TAG, "audio codec failed on EOS flush; ending audio loop", t)
        }
    }

    private fun computePtsUs(rec: AudioRecord, framesInRead: Int): Long {
        val chunkStartFrame = totalFramesRead
        totalFramesRead += framesInRead

        var ptsNs: Long
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.N) {
            val ts = AudioTimestamp()
            if (rec.getTimestamp(ts, AudioTimestamp.TIMEBASE_MONOTONIC) ==
                AudioRecord.SUCCESS
            ) {
                // Re-anchor on EVERY chunk (issue #302): this chunk
                // is mapped through the CURRENT (framePosition,
                // nanoTime) pair, so sample-clock drift against the
                // wall clock cannot accumulate over the take — the
                // residual error is one chunk's extrapolation. The
                // latch-once version let the emulator HAL's ~3.7%
                // fast sample clock stretch the audio track +1.32 s
                // past the video (run 52886629082).
                anchorFrames = ts.framePosition
                anchorNanos = ts.nanoTime
                ptsNs = anchorNanos +
                    (chunkStartFrame - anchorFrames) * 1_000_000_000L / sampleRate
            } else {
                ptsNs = startNanos + chunkStartFrame * 1_000_000_000L / sampleRate
            }
        } else {
            ptsNs = startNanos + chunkStartFrame * 1_000_000_000L / sampleRate
        }
        var ptsUs = (ptsNs - startNanos) / 1000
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

    fun stop() {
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
