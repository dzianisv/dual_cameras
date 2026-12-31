package com.romanslack.dual_cameras_android.pipeline

import android.media.MediaCodec
import android.media.MediaFormat
import android.media.MediaMuxer
import java.nio.ByteBuffer

/**
 * Thread-safe wrapper over [MediaMuxer] for the two encoder drain threads.
 *
 * Enforces the corrupt-file rules from ARCHITECTURE.md §12: `addTrack` only from
 * an encoder's output-format-changed; `start()` only after BOTH tracks are
 * added; all calls serialized under one lock; `stop()` only after both streams
 * signalled end-of-stream.
 *
 * Samples that arrive before start are BUFFERED and flushed in PTS
 * order when the muxer starts (issue #302 design §A3 buffer-and-flush,
 * enabled after smoke run 52895041502 proved the drop count non-zero:
 * muxerDroppedAudio=48 — the video output format arrived ~1 s after
 * the epoch on the emulator, and dropping those audio samples was the
 * head offset). Samples after stop, or beyond the buffer cap, are
 * COUNTED as dropped, never silently discarded: the counters land in
 * the AUDIO-SYNC/VIDEO-START log lines and the smoke gate requires
 * them to be 0. Codec-config and empty (EOS) buffers are not drops.
 */
class Muxer(outputPath: String, private val expectAudio: Boolean) {

    private val muxer = MediaMuxer(outputPath, MediaMuxer.OutputFormat.MUXER_OUTPUT_MPEG_4)
    private val lock = Any()

    private var videoTrack = -1
    private var audioTrack = -1
    private var started = false
    private var stopped = false

    // Drop/write counters (issue #302 §A3), all guarded by [lock].
    private var droppedVideoCount = 0L
    private var droppedAudioCount = 0L
    private var writtenVideoCount = 0L
    private var writtenAudioCount = 0L
    private var writtenVideoFirst1sCount = 0L

    val droppedVideo: Long get() = synchronized(lock) { droppedVideoCount }
    val droppedAudio: Long get() = synchronized(lock) { droppedAudioCount }
    val writtenVideo: Long get() = synchronized(lock) { writtenVideoCount }
    val writtenAudio: Long get() = synchronized(lock) { writtenAudioCount }
    val writtenVideoFirst1s: Long
        get() = synchronized(lock) { writtenVideoFirst1sCount }

    /** Written + pre-start-buffered video samples: encoder output
     *  consumption, for GL backlog pacing (issue #302). */
    val consumedVideo: Long
        get() = synchronized(lock) {
            writtenVideoCount + buffered.count { it.isVideo }
        }

    private class BufferedSample(
        val track: Int,
        val isVideo: Boolean,
        val bytes: ByteArray,
        val info: MediaCodec.BufferInfo,
    )

    private val buffered = mutableListOf<BufferedSample>()
    private var bufferedBytes = 0L

    fun addVideoTrack(format: MediaFormat) = synchronized(lock) {
        if (videoTrack < 0) videoTrack = muxer.addTrack(format)
        maybeStart()
    }

    fun addAudioTrack(format: MediaFormat) = synchronized(lock) {
        if (audioTrack < 0) audioTrack = muxer.addTrack(format)
        maybeStart()
    }

    private fun maybeStart() {
        if (started) return
        val videoReady = videoTrack >= 0
        val audioReady = !expectAudio || audioTrack >= 0
        if (videoReady && audioReady) {
            muxer.start()
            started = true
            // Flush pre-start samples in PTS order (stable across
            // tracks; per-track order is preserved by construction).
            val pending = buffered.sortedBy { it.info.presentationTimeUs }
            buffered.clear()
            bufferedBytes = 0
            for (sample in pending) {
                muxer.writeSampleData(
                    sample.track, ByteBuffer.wrap(sample.bytes), sample.info)
                countWritten(sample.isVideo, sample.info.presentationTimeUs)
            }
        }
    }

    private fun countWritten(isVideo: Boolean, ptsUs: Long) {
        if (isVideo) {
            writtenVideoCount++
            if (ptsUs <= 1_000_000L) writtenVideoFirst1sCount++
        } else {
            writtenAudioCount++
        }
    }

    fun writeVideo(buffer: ByteBuffer, info: MediaCodec.BufferInfo) =
        write(videoTrack, buffer, info, isVideo = true)

    fun writeAudio(buffer: ByteBuffer, info: MediaCodec.BufferInfo) =
        write(audioTrack, buffer, info, isVideo = false)

    private fun write(
        track: Int, buffer: ByteBuffer, info: MediaCodec.BufferInfo,
        isVideo: Boolean,
    ) {
        synchronized(lock) {
            // Codec config buffers carry CSD; that already went via
            // addTrack(). Empty (EOS) buffers are not drops either.
            val isConfigOrEmpty =
                info.flags and MediaCodec.BUFFER_FLAG_CODEC_CONFIG != 0 ||
                    info.size <= 0
            if (!isConfigOrEmpty) {
                when {
                    stopped || track < 0 -> {
                        if (isVideo) droppedVideoCount++
                        else droppedAudioCount++
                    }
                    !started -> {
                        // Buffer-and-flush (see class doc): copy the
                        // sample; the codec reuses its output buffer.
                        if (bufferedBytes + info.size > MAX_BUFFERED_BYTES) {
                            if (isVideo) droppedVideoCount++
                            else droppedAudioCount++
                        } else {
                            val bytes = ByteArray(info.size)
                            buffer.position(info.offset)
                            buffer.limit(info.offset + info.size)
                            buffer.get(bytes)
                            val copy = MediaCodec.BufferInfo().apply {
                                set(0, info.size,
                                    info.presentationTimeUs, info.flags)
                            }
                            buffered.add(
                                BufferedSample(track, isVideo, bytes, copy))
                            bufferedBytes += info.size
                        }
                    }
                    else -> {
                        buffer.position(info.offset)
                        buffer.limit(info.offset + info.size)
                        muxer.writeSampleData(track, buffer, info)
                        countWritten(isVideo, info.presentationTimeUs)
                    }
                }
            }
        }
    }

    fun stopAndRelease() = synchronized(lock) {
        if (stopped) return
        stopped = true
        // Buffered samples that never flushed (muxer never started)
        // are drops, counted as such.
        for (sample in buffered) {
            if (sample.isVideo) droppedVideoCount++ else droppedAudioCount++
        }
        buffered.clear()
        bufferedBytes = 0
        try {
            if (started) muxer.stop()
        } catch (_: Throwable) {
            // Avoid masking the original error on a short/empty track.
        } finally {
            muxer.release()
        }
    }
}

private const val MAX_BUFFERED_BYTES = 16L * 1024 * 1024
