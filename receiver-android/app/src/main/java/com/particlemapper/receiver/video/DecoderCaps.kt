package com.particlemapper.receiver.video

import android.media.MediaCodecInfo
import android.media.MediaCodecList
import android.os.Build
import org.json.JSONArray
import org.json.JSONObject

/**
 * What this device's decoders say they can do. These are the codec list's claims, not
 * measurements: some TV chips over- or under-report. Studio uses them as defaults and the user
 * can override; real performance shows in STATS.
 */
data class DecoderInfo(
    val codec: String,          // "h264" | "hevc"
    val mime: String,
    val name: String,
    val hardware: Boolean,
    val lowLatency: Boolean,
    val maxWidth: Int,
    val maxHeight: Int,
    val fps1080: Int,
    val fps2160: Int,
) {
    fun toJson(): JSONObject = JSONObject()
        .put("codec", codec).put("name", name).put("hardware", hardware).put("lowLatency", lowLatency)
        .put("maxWidth", maxWidth).put("maxHeight", maxHeight).put("fps1080", fps1080).put("fps2160", fps2160)
}

object DecoderCaps {
    private val CANDIDATE_RATES = intArrayOf(60, 50, 30, 25, 24)

    val all: List<DecoderInfo> by lazy {
        listOf("h264" to "video/avc", "hevc" to "video/hevc").mapNotNull { (codec, mime) -> best(codec, mime) }
    }

    fun forCodec(codec: String): DecoderInfo? = all.firstOrNull { it.codec == codec }

    fun toJson(): JSONArray = JSONArray().apply { all.forEach { put(it.toJson()) } }

    private fun best(codec: String, mime: String): DecoderInfo? {
        val infos = MediaCodecList(MediaCodecList.REGULAR_CODECS).codecInfos.filter { info ->
            !info.isEncoder && info.supportedTypes.any { it.equals(mime, ignoreCase = true) } &&
                !info.name.endsWith(".secure")
        }
        val described = infos.mapNotNull { describe(codec, mime, it) }
        // Hardware first, then low-latency support, then the largest supported size.
        return described.sortedWith(
            compareByDescending<DecoderInfo> { it.hardware }
                .thenByDescending { it.lowLatency }
                .thenByDescending { it.maxWidth.toLong() * it.maxHeight }
        ).firstOrNull()
    }

    private fun describe(codec: String, mime: String, info: MediaCodecInfo): DecoderInfo? {
        val caps = try { info.getCapabilitiesForType(mime) } catch (_: Exception) { return null }
        val vc = caps.videoCapabilities ?: return null
        fun fpsAt(w: Int, h: Int): Int = CANDIDATE_RATES.firstOrNull { rate ->
            try { vc.areSizeAndRateSupported(w, h, rate.toDouble()) } catch (_: Exception) { false }
        } ?: 0
        val hardware = if (Build.VERSION.SDK_INT >= 29) info.isHardwareAccelerated else isHardwareByName(info.name)
        val lowLatency = Build.VERSION.SDK_INT >= 30 &&
            caps.isFeatureSupported(MediaCodecInfo.CodecCapabilities.FEATURE_LowLatency)
        return DecoderInfo(
            codec, mime, info.name, hardware, lowLatency,
            vc.supportedWidths.upper, vc.supportedHeights.upper,
            fpsAt(1920, 1080), fpsAt(3840, 2160),
        )
    }

    private fun isHardwareByName(name: String): Boolean {
        val n = name.lowercase()
        return !(n.startsWith("omx.google.") || n.startsWith("c2.android.") || n.contains("ffmpeg") ||
            n.contains(".sw.") || n.endsWith(".sw"))
    }
}
