package com.particlemapper.receiver.proto

import org.json.JSONObject
import java.io.DataInputStream
import java.io.IOException
import java.nio.ByteBuffer

/** PMRP/1 message types and framing (docs/PROTOCOL.md §2). Pure JVM: no Android APIs. */
object Msg {
    const val HELLO = 0x01
    const val CHALLENGE = 0x02
    const val AUTH = 0x03
    const val AUTH_RESULT = 0x04
    const val STREAM_START = 0x10
    const val STREAM_STOP = 0x11
    const val VIDEO = 0x12
    const val KEYFRAME_REQUEST = 0x13
    const val FRAME_ACK = 0x14
    const val PING = 0x20
    const val PONG = 0x21
    const val STATS = 0x30
    const val COMMAND = 0x40
    const val INFO = 0x41
    const val BYE = 0x7F
}

const val PROTO_VERSION = 1
const val DEFAULT_PORT = 47800
const val SERVICE_TYPE = "_pmstudio._tcp"
const val MAX_MESSAGE = 16 * 1024 * 1024

class ProtocolException(message: String) : IOException(message)

class Message(val type: Int, val payload: ByteArray)

object Wire {
    fun encode(type: Int, payload: ByteArray = ByteArray(0)): ByteArray {
        val out = ByteBuffer.allocate(5 + payload.size)
        out.putInt(1 + payload.size)
        out.put(type.toByte())
        out.put(payload)
        return out.array()
    }

    fun encodeJson(type: Int, obj: JSONObject): ByteArray =
        encode(type, obj.toString().toByteArray(Charsets.UTF_8))

    fun read(input: DataInputStream): Message {
        val length = input.readInt()
        if (length < 1 || length > MAX_MESSAGE) throw ProtocolException("bad message length $length")
        val type = input.readUnsignedByte()
        val payload = ByteArray(length - 1)
        input.readFully(payload)
        return Message(type, payload)
    }

    fun json(payload: ByteArray): JSONObject = JSONObject(String(payload, Charsets.UTF_8))

    /** Sent as each VIDEO message arrives; the studio limits unacknowledged frames (latency control). */
    fun frameAck(streamId: Long, frameNumber: Long): ByteArray =
        encode(Msg.FRAME_ACK, ByteBuffer.allocate(8).putInt(streamId.toInt()).putInt(frameNumber.toInt()).array())

    fun ping(t0: Long): ByteArray = encode(Msg.PING, ByteBuffer.allocate(8).putLong(t0).array())

    /** PONG → (t0, t1, t2). */
    fun parsePong(payload: ByteArray): LongArray {
        if (payload.size < 24) throw ProtocolException("short PONG")
        val b = ByteBuffer.wrap(payload)
        return longArrayOf(b.long, b.long, b.long)
    }
}

/** One VIDEO message. The access unit stays inside [payload] from [DATA_OFFSET] (no copy). */
class VideoFrame(val payload: ByteArray) {
    val streamId: Long
    val frameNumber: Long
    val captureTimeUs: Long
    val flags: Int
    val codec: Int

    init {
        if (payload.size < DATA_OFFSET) throw ProtocolException("short VIDEO payload")
        val b = ByteBuffer.wrap(payload)
        streamId = b.int.toLong() and 0xFFFFFFFFL
        frameNumber = b.int.toLong() and 0xFFFFFFFFL
        captureTimeUs = b.long
        flags = b.get().toInt() and 0xFF
        codec = b.get().toInt() and 0xFF
    }

    val isKeyframe get() = flags and FLAG_KEYFRAME != 0
    val hasParameterSets get() = flags and FLAG_PARAMETER_SETS != 0
    val dataLength get() = payload.size - DATA_OFFSET

    companion object {
        const val DATA_OFFSET = 20
        const val FLAG_KEYFRAME = 0x01
        const val FLAG_PARAMETER_SETS = 0x02
        const val CODEC_H264 = 1
        const val CODEC_HEVC = 2
    }
}

fun ByteArray.hex(): String {
    val chars = "0123456789abcdef"
    val sb = StringBuilder(size * 2)
    for (b in this) {
        val v = b.toInt() and 0xFF
        sb.append(chars[v ushr 4]).append(chars[v and 0x0F])
    }
    return sb.toString()
}

fun String.unhex(): ByteArray {
    if (length % 2 != 0) throw ProtocolException("odd hex length")
    return ByteArray(length / 2) { i ->
        val hi = Character.digit(this[2 * i], 16)
        val lo = Character.digit(this[2 * i + 1], 16)
        if (hi < 0 || lo < 0) throw ProtocolException("bad hex")
        ((hi shl 4) or lo).toByte()
    }
}
