package net.oxog.phonebox.deskpanel.sidepane

import android.media.MediaCodec
import android.media.MediaCodecList
import android.media.MediaFormat
import android.os.Build
import android.os.Process
import android.view.Surface
import java.nio.ByteBuffer
import java.util.concurrent.atomic.AtomicBoolean
import java.util.concurrent.atomic.AtomicInteger
import java.util.concurrent.atomic.AtomicLong
import kotlin.concurrent.thread

/**
 * Low-latency hardware MediaCodec decoder rendering H.264 or HEVC Annex-B frames
 * directly to a full-screen Surface. API 21+ safe (guards API 23/30 keys).
 */
class VideoDecoder {
    private val codecLock = Any()
    private var codec: MediaCodec? = null
    private var currentMime: String? = null
    private var currentWidth: Int = 0
    private var currentHeight: Int = 0
    private val outputRunning = AtomicBoolean(false)
    private var outputThread: Thread? = null

    val decodedFrames = AtomicInteger(0)
    val droppedFrames = AtomicInteger(0)
    private val totalDecodeTimeUs = AtomicLong(0)

    fun averageDecodeMs(): Double {
        val count = decodedFrames.get()
        if (count == 0) return 0.0
        return (totalDecodeTimeUs.get().toDouble() / count.toDouble()) / 1000.0
    }

    fun configure(surface: Surface, width: Int, height: Int, useHevc: Boolean, fps: Int = 60, csd: ByteArray? = null) {
        val mime = if (useHevc) MediaFormat.MIMETYPE_VIDEO_HEVC else MediaFormat.MIMETYPE_VIDEO_AVC
        synchronized(codecLock) {
            if (codec != null && mime == currentMime && width == currentWidth && height == currentHeight) {
                return
            }
            releaseLocked()

            val targetFps = fps.coerceIn(30, 120)
            val patchedCsd = if (!useHevc && csd != null && csd.isNotEmpty()) {
                H264SpsPatcher.patchAnnexB(csd)
            } else {
                csd
            }

            val format = MediaFormat.createVideoFormat(mime, width, height).apply {
                setInteger(MediaFormat.KEY_FRAME_RATE, targetFps)
                if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.M) {
                    setInteger(MediaFormat.KEY_PRIORITY, 0)
                    setInteger(MediaFormat.KEY_OPERATING_RATE, (targetFps * 2).coerceAtMost(240))
                }
                if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) {
                    setInteger(MediaFormat.KEY_LOW_LATENCY, 1)
                }
                setInteger("vendor.qti-ext-dec-low-latency.enable", 1)
                if (patchedCsd != null && patchedCsd.isNotEmpty()) {
                    setByteBuffer("csd-0", ByteBuffer.wrap(patchedCsd))
                }
            }

            val decoder = MediaCodec.createDecoderByType(mime)
            decoder.configure(format, surface, null, 0)
            decoder.start()

            codec = decoder
            currentMime = mime
            currentWidth = width
            currentHeight = height

            outputRunning.set(true)
            outputThread = thread(name = "SidePane-DecoderOut", isDaemon = true) {
                Process.setThreadPriority(Process.THREAD_PRIORITY_URGENT_DISPLAY)
                drainOutputLoop(decoder)
            }
        }
    }

    fun submitFrame(data: ByteArray, timestampUs: Long, isConfig: Boolean = false, isKeyframe: Boolean = false) {
        val payload = if (currentMime == MediaFormat.MIMETYPE_VIDEO_AVC && (isConfig || isKeyframe)) {
            H264SpsPatcher.patchAnnexB(data)
        } else {
            data
        }
        synchronized(codecLock) {
            val decoder = codec ?: return
            try {
                val inIdx = decoder.dequeueInputBuffer(8_000)
                if (inIdx < 0) {
                    if (!isConfig) droppedFrames.incrementAndGet()
                    return
                }
                val inputBuffer = decoder.getInputBuffer(inIdx) ?: return
                inputBuffer.clear()
                if (payload.size > inputBuffer.capacity()) {
                    droppedFrames.incrementAndGet()
                    decoder.queueInputBuffer(inIdx, 0, 0, 0, 0)
                    return
                }
                inputBuffer.put(payload)
                val flags = if (isConfig) MediaCodec.BUFFER_FLAG_CODEC_CONFIG else 0
                val ptsUs = if (isConfig) 0L else (System.nanoTime() / 1_000L)
                decoder.queueInputBuffer(inIdx, 0, payload.size, ptsUs, flags)
            } catch (_: Exception) {
                if (!isConfig) droppedFrames.incrementAndGet()
            }
        }
    }

    private fun drainOutputLoop(decoder: MediaCodec) {
        val info = MediaCodec.BufferInfo()
        while (outputRunning.get()) {
            try {
                val outIdx = decoder.dequeueOutputBuffer(info, 10_000)
                if (outIdx < 0) continue

                var latestIdx = outIdx
                var latestPts = info.presentationTimeUs
                while (true) {
                    val nextIdx = decoder.dequeueOutputBuffer(info, 0)
                    if (nextIdx >= 0) {
                        decoder.releaseOutputBuffer(latestIdx, false)
                        droppedFrames.incrementAndGet()
                        latestIdx = nextIdx
                        latestPts = info.presentationTimeUs
                    } else {
                        break
                    }
                }

                decoder.releaseOutputBuffer(latestIdx, true)
                decodedFrames.incrementAndGet()
                if (latestPts > 0L) {
                    val decodeUs = (System.nanoTime() / 1_000L) - latestPts
                    if (decodeUs in 0..500_000) {
                        totalDecodeTimeUs.addAndGet(decodeUs)
                    }
                }
            } catch (_: Exception) {
                if (!outputRunning.get()) break
            }
        }
    }

    fun release() {
        synchronized(codecLock) {
            releaseLocked()
        }
    }

    private fun releaseLocked() {
        outputRunning.set(false)
        val t = outputThread
        outputThread = null
        t?.interrupt()
        try { codec?.stop() } catch (_: Exception) {}
        try { codec?.release() } catch (_: Exception) {}
        codec = null
        currentMime = null
        currentWidth = 0
        currentHeight = 0
    }

    companion object {
        fun supportsHevcHardware(): Boolean {
            val list = MediaCodecList(MediaCodecList.REGULAR_CODECS)
            return list.codecInfos.any { info ->
                !info.isEncoder &&
                    info.supportedTypes.any { it.equals(MediaFormat.MIMETYPE_VIDEO_HEVC, ignoreCase = true) }
            }
        }
    }
}
