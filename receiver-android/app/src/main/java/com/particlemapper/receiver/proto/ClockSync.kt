package com.particlemapper.receiver.proto

/**
 * Receiver-side clock offset estimate (docs/PROTOCOL.md §6): studioTime ≈ receiverTime + offset.
 * Keeps the last [window] PING/PONG samples and trusts the one with the smallest round trip,
 * because queueing delay only ever adds to a sample's error.
 */
class ClockSync(private val window: Int = 16) {
    private val rtts = LongArray(window)
    private val offsets = LongArray(window)
    private var count = 0
    private var next = 0

    @Volatile var offsetUs: Long = 0; private set
    @Volatile var rttUs: Long = 0; private set
    @Volatile var synced: Boolean = false; private set

    @Synchronized
    fun add(t0: Long, t1: Long, t2: Long, t3: Long) {
        val rtt = (t3 - t0) - (t2 - t1)
        if (rtt < 0) return
        val offset = Math.floorDiv((t1 - t0) + (t2 - t3), 2L)
        rtts[next] = rtt
        offsets[next] = offset
        next = (next + 1) % window
        if (count < window) count++
        var best = 0
        for (i in 1 until count) if (rtts[i] < rtts[best]) best = i
        rttUs = rtts[best]
        offsetUs = offsets[best]
        synced = true
    }

    fun toStudio(receiverUs: Long) = receiverUs + offsetUs
    fun toReceiver(studioUs: Long) = studioUs - offsetUs
}
