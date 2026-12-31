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
 * Samples that arrive before start (or after stop) are COUNTED as
 * dropped, never silently discarded (issue #302 design §A3): the
 * counters land in the AUDIO-SYNC/VIDEO-START log lines and the smoke
 * gate requires them to be 0. Codec-config and empty (EOS) buffers are
 * not drops.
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
                if (!started || stopped || track < 0) {
                    if (isVideo) droppedVideoCount++ else droppedAudioCount++
                } else {
                    buffer.position(info.offset)
                    buffer.limit(info.offset + info.size)
                    muxer.writeSampleData(track, buffer, info)
                    if (isVideo) {
                        writtenVideoCount++
                        if (info.presentationTimeUs <= 1_000_000L) {
                            writtenVideoFirst1sCount++
                        }
                    } else {
                        writtenAudioCount++
                    }
                }
            }
        }
    }

    fun stopAndRelease() = synchronized(lock) {
        if (stopped) return
        stopped = true
        try {
            if (started) muxer.stop()
        } catch (_: Throwable) {
            // Avoid masking the original error on a short/empty track.
        } finally {
            muxer.release()
        }
    }
}
