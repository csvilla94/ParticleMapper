package com.particlemapper.receiver.net

import com.particlemapper.receiver.proto.ClockSync
import com.particlemapper.receiver.proto.Message
import com.particlemapper.receiver.proto.Msg
import com.particlemapper.receiver.proto.Pairing
import com.particlemapper.receiver.proto.ProtocolException
import com.particlemapper.receiver.proto.VideoFrame
import com.particlemapper.receiver.proto.Wire
import com.particlemapper.receiver.proto.hex
import com.particlemapper.receiver.proto.unhex
import org.json.JSONObject
import java.io.BufferedInputStream
import java.io.DataInputStream
import java.io.IOException
import java.io.OutputStream
import java.net.InetSocketAddress
import java.net.Socket

/** Where pairing tokens are kept (SharedPreferences on the device, memory in tests). */
interface PairingStore {
    fun token(studioId: String): ByteArray?
    fun saveToken(studioId: String, token: ByteArray)
    fun forget(studioId: String)
    fun pairedStudios(): List<String>
}

class StreamConfig(json: JSONObject) {
    val streamId = json.optLong("streamId")
    val codec = json.optString("codec", "h264")
    val width = json.optInt("width", 1920)
    val height = json.optInt("height", 1080)
    val fps = json.optInt("fps", 60)
    val bitrateKbps = json.optInt("bitrateKbps")
    val latencyMode = json.optString("latencyMode", "asap")
    val targetDelayMs = json.optInt("targetDelayMs", 100)
    val displayLatencyMs = json.optInt("displayLatencyMs", 0)
}

/**
 * One PMRP/1 session with a studio (docs/PROTOCOL.md). [run] blocks on the calling thread until
 * the connection ends; a small daemon thread sends PINGs. Pure JVM so it can be unit-tested
 * against the Python test sender. Listener callbacks arrive on the network thread.
 */
class StudioClient(
    private val store: PairingStore,
    private val listener: Listener,
    private val log: (String) -> Unit = {},
    private val pinGenerator: () -> String = { Pairing.newPin() },
    private val clockUs: () -> Long = { System.nanoTime() / 1000 },
) {
    interface Listener {
        fun onPairingPin(pin: String, studioName: String) {}
        fun onAuthenticated(studioId: String, studioName: String, method: String) {}
        fun onStreamStart(config: StreamConfig) {}
        fun onStreamStop() {}
        fun onVideo(frame: VideoFrame) {}
        fun onCommand(command: JSONObject) {}
    }

    class AuthException(message: String) : IOException(message)

    val clock = ClockSync()
    @Volatile var authenticated = false; private set
    @Volatile var studioName: String = ""; private set
    @Volatile var studioId: String = ""; private set

    @Volatile private var socket: Socket? = null
    private var output: OutputStream? = null
    @Volatile private var closed = false
    private val writeLock = Any()

    /** Connects, authenticates and dispatches messages. Returns the reason the session ended. */
    fun run(host: String, port: Int, hello: JSONObject, silenceTimeoutMs: Int = 5000): String {
        val deviceId = hello.getString("deviceId")
        val s = Socket()
        socket = s
        try {
            s.tcpNoDelay = true
            s.receiveBufferSize = 1 shl 20
            s.connect(InetSocketAddress(host, port), 4000)
            s.soTimeout = silenceTimeoutMs
            output = s.getOutputStream()
            val input = DataInputStream(BufferedInputStream(s.getInputStream(), 1 shl 16))
            send(Wire.encodeJson(Msg.HELLO, hello))
            startPinger()
            return loop(input, deviceId)
        } finally {
            close()
        }
    }

    private fun loop(input: DataInputStream, deviceId: String): String {
        val nonceR = Pairing.nonce()
        var pendingMethod = ""
        var nonceS = ByteArray(0)
        var pinKey: ByteArray? = null
        while (!closed) {
            val m: Message = Wire.read(input)
            when (m.type) {
                Msg.PONG -> {
                    val t3 = clockUs()
                    val t = Wire.parsePong(m.payload)
                    clock.add(t[0], t[1], t[2], t3)
                }
                Msg.CHALLENGE -> {
                    val c = Wire.json(m.payload)
                    studioId = c.getString("studioId")
                    studioName = c.optString("studioName", "ParticleMapper Studio")
                    nonceS = c.getString("nonce").unhex()
                    val method = c.getString("method")
                    val token = store.token(studioId)
                    val auth = JSONObject().put("nonce", nonceR.hex())
                    if (method == "token" && token != null) {
                        pendingMethod = "token"
                        auth.put("method", "token").put("proof", Pairing.tokenReceiverProof(token, nonceS, deviceId).hex())
                    } else if (method == "token") {
                        pendingMethod = "none"
                        auth.put("method", "none").put("proof", "")
                    } else {
                        val pin = pinGenerator()
                        pendingMethod = "pin"
                        pinKey = Pairing.pinKey(pin, nonceS, nonceR)
                        auth.put("method", "pin").put("proof", Pairing.pinReceiverProof(pinKey, deviceId).hex())
                        log("pairing requested by '$studioName'")
                        listener.onPairingPin(pin, studioName)
                    }
                    send(Wire.encodeJson(Msg.AUTH, auth))
                }
                Msg.AUTH_RESULT -> {
                    val r = Wire.json(m.payload)
                    if (!r.optBoolean("ok")) throw AuthException("studio refused: ${r.optString("reason")}")
                    val proof = r.getString("proof").unhex()
                    when (pendingMethod) {
                        "token" -> {
                            val token = store.token(studioId) ?: throw AuthException("token vanished")
                            if (!Pairing.same(proof, Pairing.tokenStudioProof(token, nonceR, studioId))) {
                                throw AuthException("studio failed the token proof")
                            }
                        }
                        "pin" -> {
                            val key = pinKey ?: throw AuthException("no PIN challenge")
                            if (!Pairing.same(proof, Pairing.pinStudioProof(key, studioId))) {
                                throw AuthException("studio failed the PIN proof")
                            }
                            store.saveToken(studioId, Pairing.unwrapToken(key, r.getString("token").unhex()))
                        }
                        else -> throw AuthException("unexpected AUTH_RESULT")
                    }
                    authenticated = true
                    log("authenticated with '$studioName' ($pendingMethod)")
                    listener.onAuthenticated(studioId, studioName, pendingMethod)
                }
                Msg.BYE -> return Wire.json(m.payload).optString("reason", "bye")
                else -> if (authenticated) dispatch(m)
            }
        }
        return "closed"
    }

    private fun dispatch(m: Message) {
        when (m.type) {
            Msg.VIDEO -> {
                val frame = VideoFrame(m.payload)
                trySend(Wire.frameAck(frame.streamId, frame.frameNumber))
                listener.onVideo(frame)
            }
            Msg.STREAM_START -> listener.onStreamStart(StreamConfig(Wire.json(m.payload)))
            Msg.STREAM_STOP -> listener.onStreamStop()
            Msg.COMMAND -> listener.onCommand(Wire.json(m.payload))
            else -> {} // unknown types are ignored (forward compatibility)
        }
    }

    private fun startPinger() {
        val t = Thread({
            val start = System.nanoTime()
            try {
                while (!closed) {
                    send(Wire.ping(clockUs()))
                    val elapsedMs = (System.nanoTime() - start) / 1_000_000
                    Thread.sleep(if (elapsedMs < 3000) 250 else 1000)
                }
            } catch (_: Exception) {
                // connection gone; run() notices too
            }
        }, "pm-ping")
        t.isDaemon = true
        t.start()
    }

    /** Thread-safe. Throws if the connection is gone. */
    fun send(bytes: ByteArray) {
        val out = output ?: throw ProtocolException("not connected")
        synchronized(writeLock) { out.write(bytes); out.flush() }
    }

    /** Best effort; never throws. */
    fun trySend(bytes: ByteArray) {
        try { send(bytes) } catch (_: IOException) {}
    }

    fun requestKeyframe(reason: String) =
        trySend(Wire.encodeJson(Msg.KEYFRAME_REQUEST, JSONObject().put("reason", reason)))

    fun close() {
        closed = true
        try { socket?.close() } catch (_: IOException) {}
    }
}
