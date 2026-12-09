package app.storycam

import android.media.MediaCodec
import android.media.MediaExtractor
import android.media.MediaFormat
import android.util.Log
import java.io.File
import java.io.FileOutputStream
import java.nio.ByteBuffer
import java.nio.ByteOrder
import java.util.concurrent.atomic.AtomicBoolean
import java.util.concurrent.atomic.AtomicInteger
import java.util.concurrent.atomic.AtomicLong

/**
 * Extracts the audio track of an .mp4 and writes it as a 16 kHz mono 16-bit
 * WAV — the exact input sherpa-onnx Whisper expects. Used by the
 * auto-captions post-processing path (example app only).
 */
object AudioExtractor {
    private const val TAG = "AudioExtractor"
    const val TARGET_SAMPLE_RATE = 16000

    fun extractToWav(mp4Path: String, wavPath: String) {
        val extractor = MediaExtractor()
        try {
            extractor.setDataSource(mp4Path)
            val track = selectTrack(extractor, "audio/")
                ?: throw IllegalArgumentException("no audio track in $mp4Path")
            val format = extractor.getTrackFormat(track)
            val mime = format.getString(MediaFormat.KEY_MIME)
                ?: throw IllegalArgumentException("audio track has no mime")
            val srcRate = format.getInteger(MediaFormat.KEY_SAMPLE_RATE)
            val srcChannels = format.getInteger(MediaFormat.KEY_CHANNEL_COUNT)

            extractor.selectTrack(track)
            val decoder = MediaCodec.createDecoderByType(mime)
            // Independent watchdog (issue #139, mirroring
            // CaptionBurner.burn): decodeAll's loop only checks
            // progress between MediaCodec calls, so a dequeue wedged
            // inside the codec HAL hangs the extraction forever. A
            // separate daemon thread watches this progress timestamp
            // — updated on configure/start completion, decoder
            // input-buffer grant, sample read, and output-buffer
            // consumption — and force-releases the decoder after
            // 30 s without progress, which unblocks the wedged call
            // with an exception so extraction aborts with a legible
            // error instead of hanging unboundedly. The watchdog is
            // armed before configure+start so a codec-setup wedge is
            // covered too: release is valid from any codec state,
            // and a wedged configure/start surfaces as an exception
            // the catch below converts into the stall abort.
            // createDecoderByType above stays uncovered — no codec
            // handle exists to release until it returns.
            val lastProgressMs = AtomicLong(
                android.os.SystemClock.elapsedRealtime())
            val stalled = AtomicBoolean(false)
            val watchdogRunning = AtomicBoolean(true)
            // Atomic: the watchdog thread reads the counters for its
            // stall message while the decode loop increments them.
            val inputSamples = AtomicInteger(0)
            val pcmBytes = AtomicLong(0)
            fun markProgress() {
                lastProgressMs.set(android.os.SystemClock.elapsedRealtime())
            }
            fun stallError(cause: Throwable? = null) = IllegalStateException(
                "decoder stalled: no progress in 30 s " +
                    "(mime=$mime samples=${inputSamples.get()} " +
                    "bytes=${pcmBytes.get()})", cause)

            // Watchdog thread: daemon, stopped and joined in the
            // finally below on every exit path. Release races with
            // the finally cleanup are guarded (double-release caught
            // on both sides).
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
                            "(mime=$mime samples=${inputSamples.get()} " +
                            "bytes=${pcmBytes.get()}); " +
                            "force-releasing decoder")
                        try { decoder.release() } catch (_: Throwable) {}
                        break
                    }
                }
            }
            watchdog.isDaemon = true
            watchdog.name = "AudioExtractor-watchdog"
            markProgress()
            watchdog.start()
            try {
                decoder.configure(format, null, null, 0)
                markProgress()
                decoder.start()
                markProgress()
                val pcm = decodeAll(decoder, extractor, mime,
                    { markProgress() }, stalled, inputSamples, pcmBytes)
                // Codec work is done; reset the clock so the CPU-only
                // resample/write phase is never misread as a stall.
                markProgress()
                val mono16k = resampleToMono16k(pcm, srcRate, srcChannels)
                writeWav(File(wavPath), mono16k)
            } catch (e: Throwable) {
                // A codec exception after the watchdog fired is the
                // force-release unblocking a wedged call: report the
                // stall, not the raw codec error. Any other failure
                // propagates unchanged.
                if (stalled.get()) throw stallError(e)
                throw e
            } finally {
                watchdogRunning.set(false)
                watchdog.interrupt()
                try { watchdog.join(2_000) } catch (_: Throwable) {}
                try { decoder.stop() } catch (_: Throwable) {}
                try { decoder.release() } catch (_: Throwable) {}
            }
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
     * Decode the whole selected track into interleaved 16-bit PCM.
     *
     * [markProgress] feeds the watchdog in [extractToWav]: it is
     * called on every input-buffer grant, sample read, and
     * output-buffer consumption, so 30 s without a call means the
     * codec is wedged, not slow — a live codec answers the 10 ms
     * dequeue timeouts continuously. When the watchdog fires it
     * sets [stalled] and force-releases the decoder; this loop then
     * aborts with the stall error (or the wedged dequeue throws and
     * the caller converts it). [inputSamples]/[pcmBytes] carry the
     * progress counters the stall error names.
     */
    private fun decodeAll(
        decoder: MediaCodec,
        extractor: MediaExtractor,
        mime: String,
        markProgress: () -> Unit,
        stalled: AtomicBoolean,
        inputSamples: AtomicInteger,
        pcmBytes: AtomicLong,
    ): ByteArray {
        val out = mutableListOf<Byte>()
        val info = MediaCodec.BufferInfo()
        var inputDone = false
        var outputDone = false
        while (!outputDone) {
            if (stalled.get()) {
                throw IllegalStateException(
                    "decoder stalled: no progress in 30 s " +
                        "(mime=$mime samples=${inputSamples.get()} " +
                        "bytes=${pcmBytes.get()})")
            }
            if (!inputDone) {
                val inIndex = decoder.dequeueInputBuffer(10_000)
                if (inIndex >= 0) {
                    markProgress() // decoder input-buffer grant
                    val buf = decoder.getInputBuffer(inIndex)!!
                    val n = extractor.readSampleData(buf, 0)
                    if (n < 0) {
                        decoder.queueInputBuffer(inIndex, 0, 0, 0,
                            MediaCodec.BUFFER_FLAG_END_OF_STREAM)
                        inputDone = true
                    } else {
                        decoder.queueInputBuffer(inIndex, 0, n,
                            extractor.sampleTime, 0)
                        extractor.advance()
                        inputSamples.incrementAndGet()
                        markProgress() // sample read
                    }
                }
            }
            val outIndex = decoder.dequeueOutputBuffer(info, 10_000)
            when {
                outIndex >= 0 -> {
                    markProgress() // output-buffer consumption
                    if (info.size > 0) {
                        pcmBytes.addAndGet(info.size.toLong())
                        val buf = decoder.getOutputBuffer(outIndex)!!
                        val chunk = ByteArray(info.size)
                        buf.position(info.offset)
                        buf.get(chunk)
                        chunk.forEach { out.add(it) }
                    }
                    decoder.releaseOutputBuffer(outIndex, false)
                    if (info.flags and MediaCodec.BUFFER_FLAG_END_OF_STREAM != 0) {
                        outputDone = true
                    }
                }
                outIndex == MediaCodec.INFO_OUTPUT_FORMAT_CHANGED -> markProgress()
            }
        }
        return out.toByteArray()
    }

    /** Downmix to mono and linearly resample to 16 kHz. */
    private fun resampleToMono16k(
        pcm: ByteArray, srcRate: Int, srcChannels: Int,
    ): ShortArray {
        if (pcm.isEmpty()) return ShortArray(0)
        val src = ByteBuffer.wrap(pcm).order(ByteOrder.LITTLE_ENDIAN).asShortBuffer()
        val srcFrames = src.remaining() / srcChannels
        // Downmix: average channels.
        val mono = FloatArray(srcFrames)
        for (i in 0 until srcFrames) {
            var sum = 0f
            for (c in 0 until srcChannels) sum += src.get(i * srcChannels + c)
            mono[i] = sum / srcChannels
        }
        if (srcRate == TARGET_SAMPLE_RATE) {
            return ShortArray(mono.size) { mono[it].toInt().coerceIn(-32768, 32767).toShort() }
        }
        val ratio = TARGET_SAMPLE_RATE.toDouble() / srcRate
        val dstFrames = (srcFrames * ratio).toInt()
        return ShortArray(dstFrames) { i ->
            val pos = i / ratio
            val i0 = pos.toInt().coerceIn(0, srcFrames - 1)
            val i1 = (i0 + 1).coerceIn(0, srcFrames - 1)
            val frac = (pos - i0).toFloat()
            val v = mono[i0] * (1 - frac) + mono[i1] * frac
            v.toInt().coerceIn(-32768, 32767).toShort()
        }
    }

    private fun writeWav(file: File, pcm: ShortArray) {
        FileOutputStream(file).use { fos ->
            val dataSize = pcm.size * 2
            val header = ByteBuffer.allocate(44).order(ByteOrder.LITTLE_ENDIAN)
            header.put("RIFF".toByteArray())
            header.putInt(36 + dataSize)
            header.put("WAVE".toByteArray())
            header.put("fmt ".toByteArray())
            header.putInt(16) // PCM chunk size
            header.putShort(1) // PCM format
            header.putShort(1) // mono
            header.putInt(TARGET_SAMPLE_RATE)
            header.putInt(TARGET_SAMPLE_RATE * 2) // byte rate
            header.putShort(2) // block align
            header.putShort(16) // bits per sample
            header.put("data".toByteArray())
            header.putInt(dataSize)
            fos.write(header.array())
            val bytes = ByteBuffer.allocate(dataSize).order(ByteOrder.LITTLE_ENDIAN)
            bytes.asShortBuffer().put(pcm)
            fos.write(bytes.array())
        }
    }
}
