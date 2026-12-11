package com.particlemapper.receiver

import android.content.Context
import android.os.Build
import android.os.Handler
import android.os.Looper
import android.util.Log
import android.view.Display
import com.particlemapper.receiver.net.ReceiverStats
import com.particlemapper.receiver.net.StreamConfig
import com.particlemapper.receiver.net.StudioClient
import com.particlemapper.receiver.net.StudioDiscovery
import com.particlemapper.receiver.proto.DEFAULT_PORT
import com.particlemapper.receiver.proto.Msg
import com.particlemapper.receiver.proto.PROTO_VERSION
import com.particlemapper.receiver.proto.VideoFrame
import com.particlemapper.receiver.proto.Wire
import com.particlemapper.receiver.video.DecoderCaps
import com.particlemapper.receiver.video.VideoDecoder
import org.json.JSONArray
import org.json.JSONObject
import java.net.Inet4Address
import java.net.NetworkInterface

/**
 * Keeps one studio connection alive: discover (or use the manual address) → connect →
 * authenticate → decode, and on any failure go black and retry with back-off.
 * UI updates are delivered to [ui] on the main thread.
 */
class ReceiverController(
    private val context: Context,
    private val settings: ReceiverSettings,
    private val display: Display?,
    private val ui: Ui,
) {
    enum class Phase { SEARCHING, CONNECTING, PAIRING, CONNECTED, STREAMING }

    data class Status(
        val phase: Phase,
        val detail: String = "",
        val pin: String = "",
        val studioName: String = "",
    )

    interface Ui {
        fun onStatus(status: Status)
        fun onCommand(command: JSONObject)
        fun onStreaming(streaming: Boolean)
    }

    val stats = ReceiverStats()
    private val main = Handler(Looper.getMainLooper())
    private val discovery = StudioDiscovery(context)
    @Volatile private var client: StudioClient? = null
    @Volatile private var running = false
    /** Bumped by every start(), so a loop left over from before a restart() exits. */
    @Volatile private var generation = 0
    private var worker: Thread? = null
    private var statsThread: Thread? = null

    val decoder = VideoDecoder(
        stats,
        clock = { client?.clock },
        requestKeyframe = { reason -> client?.requestKeyframe(reason) },
        onFirstFrame = { main.post { ui.onStreaming(true) } },
    )

    fun start() {
        if (running) return
        running = true
        val gen = ++generation
        if (settings.manualAddress.isEmpty()) discovery.start()
        worker = Thread({ connectionLoop(gen) }, "pm-connection").apply { start() }
        statsThread = Thread({ statsLoop(gen) }, "pm-stats").apply { isDaemon = true; start() }
    }

    fun stop() {
        running = false
        client?.close()
        worker?.interrupt()
        statsThread?.interrupt()
        worker = null
        discovery.stop()
        decoder.stop()
    }

    /** Settings changed (address, name): reconnect with the new values. */
    fun restart() {
        stop()
        start()
    }

    fun sendName(name: String) {
        client?.trySend(Wire.encodeJson(Msg.INFO, JSONObject().put("name", name)))
    }

    private fun status(s: Status) {
        main.post { ui.onStatus(s) }
    }

    private fun connectionLoop(gen: Int) {
        var backoffMs = 500L
        while (running && gen == generation) {
            val target = resolveTarget()
            if (target == null) {
                status(Status(Phase.SEARCHING, "Looking for ParticleMapper Studio on this network…"))
                sleep(1000)
                continue
            }
            val (host, port, label) = target
            status(Status(Phase.CONNECTING, "Connecting to $label…"))
            val started = System.currentTimeMillis()
            val c = StudioClient(settings, listener, log = { Log.i(TAG, it) })
            client = c
            val reason = try {
                c.run(host, port, hello())
            } catch (e: StudioClient.AuthException) {
                "pairing failed: ${e.message}"
            } catch (e: Exception) {
                e.message ?: e.javaClass.simpleName
            }
            if (client === c) client = null
            decoder.stop()
            main.post { ui.onStreaming(false) }
            Log.i(TAG, "session ended: $reason")
            if (!running || gen != generation) break
            status(Status(Phase.SEARCHING, "Disconnected ($reason). Reconnecting…"))
            if (System.currentTimeMillis() - started > 10_000) backoffMs = 500
            sleep(backoffMs)
            backoffMs = minOf(backoffMs * 2, 5000)
        }
    }

    private fun resolveTarget(): Triple<String, Int, String>? {
        val manual = settings.manualAddress
        if (manual.isNotEmpty()) {
            val host = manual.substringBeforeLast(':', manual).trim()
            val port = manual.substringAfterLast(':', "").toIntOrNull() ?: DEFAULT_PORT
            return Triple(host, port, "$host:$port")
        }
        val s = discovery.pick(settings.pairedStudios(), settings.lastStudioId) ?: return null
        return Triple(s.host, s.port, "'${s.name}' (${s.host})")
    }

    private val listener = object : StudioClient.Listener {
        override fun onPairingPin(pin: String, studioName: String) =
            status(Status(Phase.PAIRING, "Enter this PIN in ParticleMapper Studio", pin, studioName))

        override fun onAuthenticated(studioId: String, studioName: String, method: String) {
            settings.lastStudioId = studioId
            status(Status(Phase.CONNECTED, "Connected. Waiting for a screen to be assigned…", studioName = studioName))
        }

        override fun onStreamStart(config: StreamConfig) {
            Log.i(TAG, "stream ${config.width}x${config.height}@${config.fps} ${config.codec} ${config.latencyMode}")
            decoder.startStream(config)
            status(Status(Phase.STREAMING, "${config.width}×${config.height} @ ${config.fps}",
                studioName = client?.studioName ?: ""))
        }

        override fun onStreamStop() {
            decoder.stop()
            main.post { ui.onStreaming(false) }
            status(Status(Phase.CONNECTED, "Connected. No screen assigned.", studioName = client?.studioName ?: ""))
        }

        override fun onVideo(frame: VideoFrame) {
            val arrivalUs = System.nanoTime() / 1000
            val cs = client?.clock
            val net = if (cs != null && cs.synced) (cs.toStudio(arrivalUs) - frame.captureTimeUs) / 1000.0 else null
            stats.onReceived(frame.dataLength, net)
            decoder.submit(frame, arrivalUs)
        }

        override fun onCommand(command: JSONObject) {
            when (command.optString("cmd")) {
                "rename" -> settings.name = command.optString("name", settings.name)
                "timing" -> decoder.setTiming(
                    command.optString("latencyMode", decoder.latencyMode),
                    command.optInt("targetDelayMs", (decoder.targetDelayUs / 1000).toInt()),
                    command.optInt("displayLatencyMs", (decoder.displayLatencyUs / 1000).toInt()),
                )
            }
            main.post { ui.onCommand(command) }
        }
    }

    private fun statsLoop(gen: Int) {
        try {
            while (running && gen == generation) {
                Thread.sleep(1000)
                val c = client ?: continue
                if (!c.authenticated) continue
                val cs = c.clock
                val json = stats.snapshot(System.nanoTime() / 1000, cs.offsetUs, cs.rttUs, cs.synced)
                val fps = json.getJSONObject("fps")
                val lat = json.getJSONObject("latencyMs")
                stats.lastSummary = "${fps.getInt("render")} fps · ${json.getLong("kbps") / 1000.0} Mbit/s · " +
                    "net ${lat.getDouble("network")} ms · e2e ${lat.getDouble("endToEnd")} ms · " +
                    "rtt ${cs.rttUs / 1000.0} ms · dropped ${json.getLong("dropped")}"
                c.trySend(Wire.encodeJson(Msg.STATS, json))
            }
        } catch (_: InterruptedException) {}
    }

    private fun hello(): JSONObject {
        val d = JSONObject()
        if (display != null) {
            val mode = display.mode
            d.put("width", mode.physicalWidth).put("height", mode.physicalHeight)
                .put("refreshHz", Math.round(mode.refreshRate * 100) / 100.0)
        }
        return JSONObject()
            .put("proto", PROTO_VERSION)
            .put("deviceId", settings.deviceId)
            .put("name", settings.name)
            .put("model", Build.MODEL)
            .put("manufacturer", Build.MANUFACTURER)
            .put("app", BuildConfigVersion.NAME)
            .put("sdk", Build.VERSION.SDK_INT)
            .put("display", d)
            .put("decoders", DecoderCaps.toJson())
            .put("pairedStudios", JSONArray(settings.pairedStudios()))
    }

    private fun sleep(ms: Long) {
        try { Thread.sleep(ms) } catch (_: InterruptedException) {}
    }

    companion object {
        private const val TAG = "PMReceiver"

        /** This device's IPv4 addresses on the local network, for the setup screen. */
        fun localAddresses(): List<String> = try {
            NetworkInterface.getNetworkInterfaces().toList()
                .filter { it.isUp && !it.isLoopback }
                .flatMap { it.inetAddresses.toList() }
                .filterIsInstance<Inet4Address>()
                .map { it.hostAddress ?: "" }
                .filter { it.isNotEmpty() }
        } catch (_: Exception) { emptyList() }
    }
}

/** Avoids enabling BuildConfig generation just for the version string. */
object BuildConfigVersion { const val NAME = "0.1.0" }
