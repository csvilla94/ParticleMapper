package com.particlemapper.receiver.video

/** Annex-B helpers: locate NAL units and pull out parameter sets for MediaCodec's csd buffers. */
object AnnexB {
    /** Byte ranges (start inclusive, end exclusive) of NAL payloads, without start codes. */
    fun nalRanges(data: ByteArray, from: Int = 0, to: Int = data.size): List<IntArray> {
        val starts = ArrayList<IntArray>() // [start code position, payload start]
        var i = from
        while (i + 3 <= to) {
            if (data[i].toInt() == 0 && data[i + 1].toInt() == 0 && data[i + 2].toInt() == 1) {
                starts.add(intArrayOf(i, i + 3))
                i += 3
            } else {
                i++
            }
        }
        val out = ArrayList<IntArray>(starts.size)
        for (k in starts.indices) {
            val begin = starts[k][1]
            var end = if (k + 1 < starts.size) starts[k + 1][0] else to
            // A 4-byte start code (00 00 00 01) leaves its first zero on the previous NAL.
            if (k + 1 < starts.size) while (end > begin && data[end - 1].toInt() == 0) end--
            if (end > begin) out.add(intArrayOf(begin, end))
        }
        return out
    }

    fun h264Type(first: Byte) = first.toInt() and 0x1F
    fun hevcType(first: Byte) = (first.toInt() shr 1) and 0x3F

    private val START = byteArrayOf(0, 0, 0, 1)

    private fun withStartCode(data: ByteArray, r: IntArray): ByteArray {
        val out = ByteArray(4 + r[1] - r[0])
        System.arraycopy(START, 0, out, 0, 4)
        System.arraycopy(data, r[0], out, 4, r[1] - r[0])
        return out
    }

    /** H.264: (SPS, PPS) with start codes, for csd-0 and csd-1; null if either is missing. */
    fun h264ParameterSets(data: ByteArray, from: Int, to: Int = data.size): Pair<ByteArray, ByteArray>? {
        var sps: ByteArray? = null
        var pps: ByteArray? = null
        for (r in nalRanges(data, from, to)) {
            when (h264Type(data[r[0]])) {
                7 -> if (sps == null) sps = withStartCode(data, r)
                8 -> if (pps == null) pps = withStartCode(data, r)
            }
        }
        return if (sps != null && pps != null) Pair(sps, pps) else null
    }

    /** HEVC: VPS+SPS+PPS concatenated with start codes, for csd-0; null if any is missing. */
    fun hevcParameterSets(data: ByteArray, from: Int, to: Int = data.size): ByteArray? {
        val found = HashMap<Int, ByteArray>()
        for (r in nalRanges(data, from, to)) {
            val t = hevcType(data[r[0]])
            if (t in 32..34 && t !in found) found[t] = withStartCode(data, r)
        }
        if (found.size < 3) return null
        return found[32]!! + found[33]!! + found[34]!!
    }
}
