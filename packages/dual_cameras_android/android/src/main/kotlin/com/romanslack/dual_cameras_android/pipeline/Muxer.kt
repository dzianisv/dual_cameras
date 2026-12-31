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
 * Issue #302 — the audio track is written through a pending queue
 * bounded by the video track, which fixes the head offset and the
 * static tail at the file level, whatever the clocks/HAL did:
 *  - HEAD: audio samples produced before the muxer starts (the
 *    audio codec is ready ~0.75 s before the video track on the
 *    emulator) used to be DROPPED by the not-started check, so the
 *    file's first audio sample carried PTS ~0.75 s while the first
 *    video frame sat at 0. Queued samples survive until start.
 *  - TAIL: a queued audio sample is written only once the video
 *    track's last written PTS covers it (+ [AUDIO_VIDEO_SLACK_US]);
 *    at stop, queued samples past that bound are dropped. The
 *    file can never carry audio past the final picture — the
 *    frozen last frame Den reported — even when the camera HAL
 *    ends the video track seconds before the take ends.
 */
class Muxer(outputPath: String, private val expectAudio: Boolean) {

    private val muxer = MediaMuxer(outputPath, MediaMuxer.OutputFormat.MUXER_OUTPUT_MPEG_4)
    private val lock = Any()

    private var videoTrack = -1
    private var audioTrack = -1
    private var started = false
    private var stopped = false

    private data class Pending(val ptsUs: Long, val flags: Int, val bytes: ByteArray)

    private val pendingAudio = ArrayDeque<Pending>()
    private var lastVideoPtsUs = -1L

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
            flushAudioLocked(final = false)
        }
    }

    fun writeVideo(buffer: ByteBuffer, info: MediaCodec.BufferInfo) =
        synchronized(lock) {
            if (!started || stopped || videoTrack < 0) return
            // Codec config buffers carry CSD; that already went via addTrack().
            if (info.flags and MediaCodec.BUFFER_FLAG_CODEC_CONFIG != 0) return
            if (info.size <= 0) return
            buffer.position(info.offset)
            buffer.limit(info.offset + info.size)
            muxer.writeSampleData(videoTrack, buffer, info)
            if (info.presentationTimeUs > lastVideoPtsUs) {
                lastVideoPtsUs = info.presentationTimeUs
            }
            flushAudioLocked(final = false)
        }

    fun writeAudio(buffer: ByteBuffer, info: MediaCodec.BufferInfo) =
        synchronized(lock) {
            if (stopped) return
            // Codec config buffers carry CSD; that already went via addTrack().
            if (info.flags and MediaCodec.BUFFER_FLAG_CODEC_CONFIG != 0) return
            if (info.size <= 0) return
            buffer.position(info.offset)
            buffer.limit(info.offset + info.size)
            val bytes = ByteArray(info.size)
            buffer.get(bytes)
            pendingAudio.addLast(
                Pending(info.presentationTimeUs, info.flags, bytes))
            flushAudioLocked(final = false)
        }

    /**
     * Write queued audio the video track already covers. Before the
     * first video sample lands, everything is held (the video track
     * defines the file's timeline). At [final] (stop), queued
     * samples past the bound are dropped instead of held; with no
     * video track at all, everything is kept.
     */
    private fun flushAudioLocked(final: Boolean) {
        if (!started || audioTrack < 0) return
        val bound = when {
            lastVideoPtsUs >= 0 -> lastVideoPtsUs + AUDIO_VIDEO_SLACK_US
            final -> Long.MAX_VALUE
            else -> -1L
        }
        while (true) {
            val head = pendingAudio.firstOrNull() ?: return
            if (head.ptsUs > bound) {
                if (!final) return
                pendingAudio.removeFirst() // overrun past the last picture
                continue
            }
            pendingAudio.removeFirst()
            val info = MediaCodec.BufferInfo().apply {
                set(0, head.bytes.size, head.ptsUs, head.flags)
            }
            muxer.writeSampleData(audioTrack, ByteBuffer.wrap(head.bytes), info)
        }
    }

    fun stopAndRelease() = synchronized(lock) {
        if (stopped) return
        stopped = true
        try {
            flushAudioLocked(final = true)
            if (started) muxer.stop()
        } catch (_: Throwable) {
            // Avoid masking the original error on a short/empty track.
        } finally {
            muxer.release()
        }
    }

    companion object {
        // How far past the last written video PTS audio may extend:
        // covers the last frame's own duration (unknown to the
        // muxer; ~0.03 s at 30 fps, up to ~0.3 s on the crawling
        // emulator) plus one AAC frame, and nothing more.
        private const val AUDIO_VIDEO_SLACK_US = 300_000L
    }
}
