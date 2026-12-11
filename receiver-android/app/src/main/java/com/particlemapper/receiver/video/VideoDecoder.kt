package com.particlemapper.receiver.video

import android.media.MediaCodec
import android.media.MediaFormat
import android.os.Build
import android.os.Handler
import android.os.HandlerThread
import android.os.Process
import android.util.Log
import android.view.Surface
import com.particlemapper.receiver.net.ReceiverStats
import com.particlemapper.receiver.net.StreamConfig
import com.particlemapper.receiver.proto.ClockSync
import com.particlemapper.receiver.proto.VideoFrame
import java.nio.ByteBuffer
import java.util.ArrayDeque
import java.util.concurrent.atomic.AtomicInteger

/**
 * Hardware decoding straight onto the SurfaceView's surface (no copies through app memory after
 * the network read). Runs MediaCodec in asynchronous mode on its own high-priority thread.
 *
 * Latency policy: the studio bounds how many frames are in flight (its "max frames in flight",
 * 1–8), so after a Wi-Fi stall a short burst arrives at once. The hardware decoders take about
 * 8 ms a frame, so a burst is decoded through, keeping the reference chain intact; throwing it
 * away would cost a keyframe round trip during which nothing can be shown. Only a backlog beyond
 * [MAX_PENDING] (more than the studio can have in flight) is dropped and resynchronised on a
 * keyframe, so delay still cannot build up.
 */
class VideoDecoder(
    private val stats: ReceiverStats,
    private val clock: () -> ClockSync?,
    private val requestKeyframe: (String) -> Unit,
    private val onFirstFrame: () -> Unit,
) {
    private val thread = HandlerThread("pm-decoder", Process.THREAD_PRIORITY_URGENT_DISPLAY).apply { start() }
    private val handler = Handler(thread.looper)
    private val posted = AtomicInteger()

    // Everything below is touched only on the decoder thread.
    private var surface: Surface? = null
    private var config: StreamConfig? = null
    private var codec: MediaCodec? = null
    private var codecKey = ""
    private val freeInputs = ArrayDeque<Int>()
    private val pending = ArrayDeque<VideoFrame>()
    private val arrivals = LinkedHashMap<Long, Long>() // captureTimeUs → arrival (receiver us)
    private var waitingForKey = true
    private var lastFrameNumber = -1L
    private var shownFirst = false
    private var lastKeyRequestMs = 0L

    @Volatile var latencyMode = "asap"
    @Volatile var targetDelayUs = 100_000L
    @Volatile var displayLatencyUs = 0L

    fun setSurface(s: Surface?) = handler.post {
        if (s == null) release("surface gone")
        surface = s
        if (s != null) needKeyframe("surface ready")
    }

    fun startStream(c: StreamConfig) = handler.post {
        config = c
        latencyMode = c.latencyMode
        targetDelayUs = c.targetDelayMs * 1000L
        displayLatencyUs = c.displayLatencyMs * 1000L
        lastFrameNumber = -1
        release("new stream")
        needKeyframe("stream start")
    }

    fun stop() = handler.post {
        config = null
        release("stopped")
    }

    fun setTiming(mode: String, targetDelayMs: Int, displayLatencyMs: Int) {
        latencyMode = mode
        targetDelayUs = targetDelayMs * 1000L
        displayLatencyUs = displayLatencyMs * 1000L
    }

    /** Network thread. Never blocks. */
    fun submit(frame: VideoFrame, arrivalUs: Long) {
        if (posted.incrementAndGet() > MAX_POSTED) {
            // The decoder thread is far behind: drop, and resynchronise on a keyframe.
            posted.decrementAndGet()
            stats.dropped.incrementAndGet()
            handler.post { needKeyframe("decoder thread behind") }
            return
        }
        handler.post {
            posted.decrementAndGet()
            onFrame(frame, arrivalUs)
        }
    }

    fun shutdown() {
        handler.post { release("shutdown") }
        thread.quitSafely()
    }

    private fun onFrame(f: VideoFrame, arrivalUs: Long) {
        val c = config ?: return
        val gap = lastFrameNumber >= 0 && f.frameNumber != lastFrameNumber + 1
        lastFrameNumber = f.frameNumber
        if (gap && !f.isKeyframe && !waitingForKey) needKeyframe("frame gap")
        if (waitingForKey && !f.isKeyframe) { stats.dropped.incrementAndGet(); return }
        if (surface == null) return
        if (f.isKeyframe) {
            val key = "${c.codec}:${c.width}x${c.height}"
            if (codec == null || key != codecKey) {
                if (!configure(c, f)) return
                codecKey = key
            }
            waitingForKey = false
        }
        if (codec == null) return
        pending.add(f)
        synchronized(arrivals) {
            arrivals[f.captureTimeUs] = arrivalUs
            while (arrivals.size > 120) arrivals.remove(arrivals.keys.first())
        }
        if (pending.size > MAX_PENDING) {
            stats.dropped.addAndGet(pending.size.toLong())
            pending.clear()
            needKeyframe("decoder backlog")
            return
        }
        stats.queueDepth = pending.size
        feed()
    }

    private fun feed() {
        val mc = codec ?: return
        while (freeInputs.isNotEmpty() && pending.isNotEmpty()) {
            val index = freeInputs.poll()!!
            val f = pending.poll()!!
            try {
                val buf: ByteBuffer = mc.getInputBuffer(index) ?: continue
                buf.clear()
                if (f.dataLength > buf.remaining()) {
                    Log.w(TAG, "access unit ${f.dataLength} B larger than input buffer ${buf.remaining()} B")
                    mc.queueInputBuffer(index, 0, 0, f.captureTimeUs, 0)
                    needKeyframe("oversized frame")
                    continue
                }
                buf.put(f.payload, VideoFrame.DATA_OFFSET, f.dataLength)
                mc.queueInputBuffer(index, 0, f.dataLength, f.captureTimeUs, 0)
            } catch (e: IllegalStateException) {
                Log.w(TAG, "queueInputBuffer: $e")
                release("codec error")
                needKeyframe("codec error")
                return
            }
        }
        stats.queueDepth = pending.size
    }

    private fun configure(c: StreamConfig, f: VideoFrame): Boolean {
        release("reconfigure")
        val hevc = c.codec == "hevc"
        val mime = if (hevc) MediaFormat.MIMETYPE_VIDEO_HEVC else MediaFormat.MIMETYPE_VIDEO_AVC
        val info = DecoderCaps.forCodec(c.codec)
        val format = MediaFormat.createVideoFormat(mime, c.width, c.height)
        val end = f.payload.size
        if (hevc) {
            val csd = AnnexB.hevcParameterSets(f.payload, VideoFrame.DATA_OFFSET, end) ?: return noParams()
            format.setByteBuffer("csd-0", ByteBuffer.wrap(csd))
        } else {
            val (sps, pps) = AnnexB.h264ParameterSets(f.payload, VideoFrame.DATA_OFFSET, end) ?: return noParams()
            format.setByteBuffer("csd-0", ByteBuffer.wrap(sps))
            format.setByteBuffer("csd-1", ByteBuffer.wrap(pps))
        }
        format.setInteger(MediaFormat.KEY_MAX_INPUT_SIZE, maxOf(c.width * c.height, 1 shl 20))
        format.setInteger(MediaFormat.KEY_PRIORITY, 0) // real-time
        if (Build.VERSION.SDK_INT >= 30 && info?.lowLatency == true) {
            format.setInteger(MediaFormat.KEY_LOW_LATENCY, 1)
        }
        // Vendor low-latency switches. Unknown keys are ignored by the framework; whether these do
        // anything on a given projector is unverified (see docs/STATUS.md).
        format.setInteger("vendor.qti-ext-dec-low-latency.enable", 1)
        format.setInteger("vendor.low-latency.enable", 1)
        return try {
            val mc = if (info != null) MediaCodec.createByCodecName(info.name) else MediaCodec.createDecoderByType(mime)
            mc.setCallback(callback, handler)
            mc.setOnFrameRenderedListener({ _, presentationTimeUs, nanoTime ->
                val cs = clock()
                val e2e = if (cs != null && cs.synced) (cs.toStudio(nanoTime / 1000) - presentationTimeUs) / 1000.0 else null
                stats.onRendered(e2e)
            }, handler)
            mc.configure(format, surface, null, 0)
            mc.start()
            codec = mc
            stats.decoderName = mc.name
            Log.i(TAG, "decoder ${mc.name} ${c.width}x${c.height} ${c.codec}, low latency ${info?.lowLatency}")
            true
        } catch (e: Exception) {
            Log.e(TAG, "configure failed: $e")
            release("configure failed")
            false
        }
    }

    private fun noParams(): Boolean {
        Log.w(TAG, "keyframe without parameter sets")
        needKeyframe("missing parameter sets")
        return false
    }

    private val callback = object : MediaCodec.Callback() {
        override fun onInputBufferAvailable(mc: MediaCodec, index: Int) {
            if (mc !== codec) return
            freeInputs.add(index)
            feed()
        }

        override fun onOutputBufferAvailable(mc: MediaCodec, index: Int, info: MediaCodec.BufferInfo) {
            if (mc !== codec) return
            val nowUs = System.nanoTime() / 1000
            val arrival = synchronized(arrivals) { arrivals.remove(info.presentationTimeUs) }
            stats.onDecoded(arrival?.let { (nowUs - it) / 1000.0 })
            try {
                val cs = clock()
                if (latencyMode == "synced" && cs != null && cs.synced) {
                    val presentUs = cs.toReceiver(info.presentationTimeUs + targetDelayUs - displayLatencyUs)
                    if (presentUs <= nowUs || presentUs > nowUs + 1_000_000) {
                        if (presentUs <= nowUs) stats.late.incrementAndGet()
                        mc.releaseOutputBuffer(index, true)
                    } else {
                        mc.releaseOutputBuffer(index, presentUs * 1000)
                    }
                } else {
                    mc.releaseOutputBuffer(index, true)
                }
            } catch (e: IllegalStateException) {
                Log.w(TAG, "releaseOutputBuffer: $e")
            }
            if (!shownFirst) { shownFirst = true; onFirstFrame() }
        }

        override fun onError(mc: MediaCodec, e: MediaCodec.CodecException) {
            if (mc !== codec) return
            Log.e(TAG, "codec error: ${e.diagnosticInfo} recoverable=${e.isRecoverable} transient=${e.isTransient}")
            release("codec error")
            needKeyframe("codec error")
        }

        override fun onOutputFormatChanged(mc: MediaCodec, format: MediaFormat) {
            Log.i(TAG, "output format $format")
        }
    }

    private fun needKeyframe(reason: String) {
        waitingForKey = true
        val now = System.currentTimeMillis()
        if (now - lastKeyRequestMs > 300) {
            lastKeyRequestMs = now
            stats.keyframeRequests.incrementAndGet()
            requestKeyframe(reason)
        }
    }

    private fun release(why: String) {
        val mc = codec ?: return
        codec = null
        codecKey = ""
        freeInputs.clear()
        pending.clear()
        shownFirst = false
        try { mc.stop() } catch (_: Exception) {}
        try { mc.release() } catch (_: Exception) {}
        Log.i(TAG, "decoder released ($why)")
    }

    val isRunning get() = codec != null

    companion object {
        private const val TAG = "PMDecoder"
        private const val MAX_PENDING = 10
        private const val MAX_POSTED = 16
    }
}
