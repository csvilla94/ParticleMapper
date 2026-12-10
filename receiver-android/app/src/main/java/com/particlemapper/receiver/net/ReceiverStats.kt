package com.particlemapper.receiver.net

import org.json.JSONObject
import java.util.concurrent.atomic.AtomicLong

/**
 * Counters the receiver reports in STATS (docs/PROTOCOL.md §7). Cumulative counters are atomics;
 * per-second windows are guarded by the object lock. Pure JVM.
 */
class ReceiverStats {
    val received = AtomicLong()
    val decoded = AtomicLong()
    val rendered = AtomicLong()
    val dropped = AtomicLong()
    val late = AtomicLong()
    val keyframeRequests = AtomicLong()
    @Volatile var queueDepth = 0
    @Volatile var decoderName = ""

    private var wRecv = 0
    private var wDecode = 0
    private var wRender = 0
    private var wBytes = 0L
    private var netSum = 0.0; private var netN = 0
    private var decSum = 0.0; private var decN = 0
    private var e2eSum = 0.0; private var e2eN = 0; private var e2eMax = 0.0

    @Synchronized fun onReceived(bytes: Int, networkMs: Double?) {
        received.incrementAndGet(); wRecv++; wBytes += bytes
        if (networkMs != null) { netSum += networkMs; netN++ }
    }

    @Synchronized fun onDecoded(decodeMs: Double?) {
        decoded.incrementAndGet(); wDecode++
        if (decodeMs != null) { decSum += decodeMs; decN++ }
    }

    @Synchronized fun onRendered(endToEndMs: Double?) {
        rendered.incrementAndGet(); wRender++
        if (endToEndMs != null) { e2eSum += endToEndMs; e2eN++; if (endToEndMs > e2eMax) e2eMax = endToEndMs }
    }

    /** Builds this second's STATS object and starts a new window. */
    @Synchronized fun snapshot(nowUs: Long, clockOffsetUs: Long, rttUs: Long, synced: Boolean): JSONObject {
        fun avg(sum: Double, n: Int) = if (n > 0) Math.round(sum / n * 100) / 100.0 else 0.0
        val json = JSONObject()
            .put("t", nowUs)
            .put("received", received.get()).put("decoded", decoded.get()).put("rendered", rendered.get())
            .put("dropped", dropped.get()).put("late", late.get()).put("keyframeRequests", keyframeRequests.get())
            .put("fps", JSONObject().put("recv", wRecv).put("decode", wDecode).put("render", wRender))
            .put("kbps", wBytes * 8 / 1000)
            .put("latencyMs", JSONObject()
                .put("network", avg(netSum, netN)).put("decode", avg(decSum, decN))
                .put("endToEnd", avg(e2eSum, e2eN)).put("endToEndMax", Math.round(e2eMax * 100) / 100.0))
            .put("queue", queueDepth)
            .put("clock", JSONObject().put("offsetUs", clockOffsetUs).put("rttUs", rttUs).put("synced", synced))
            .put("decoder", decoderName)
        wRecv = 0; wDecode = 0; wRender = 0; wBytes = 0
        netSum = 0.0; netN = 0; decSum = 0.0; decN = 0; e2eSum = 0.0; e2eN = 0; e2eMax = 0.0
        return json
    }

    /** Last snapshot's headline numbers, for the on-screen diagnostics line. */
    @Volatile var lastSummary = ""
}
