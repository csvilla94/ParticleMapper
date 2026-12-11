package com.particlemapper.receiver

import android.app.Activity
import android.app.AlertDialog
import android.content.Context
import android.content.Intent
import android.net.Uri
import android.net.wifi.WifiManager
import android.os.Build
import android.os.Bundle
import android.os.Handler
import android.os.Looper
import android.provider.Settings
import android.text.InputType
import android.view.KeyEvent
import android.view.SurfaceHolder
import android.view.SurfaceView
import android.view.View
import android.view.WindowInsets
import android.view.WindowInsetsController
import android.view.WindowManager
import android.widget.EditText
import android.widget.TextView
import android.widget.Toast
import com.particlemapper.receiver.video.DecoderCaps
import org.json.JSONObject

/**
 * The whole receiver UI: a full-screen video surface, a black cover, and a status card that is
 * only shown while idle or pairing. Remote: OK / Menu opens settings; Back twice exits.
 */
class MainActivity : Activity(), ReceiverController.Ui {
    private lateinit var settings: ReceiverSettings
    private lateinit var controller: ReceiverController
    private lateinit var black: View
    private lateinit var info: View
    private lateinit var nameView: TextView
    private lateinit var statusView: TextView
    private lateinit var pinView: TextView
    private lateinit var addressView: TextView
    private lateinit var diagView: TextView
    private lateinit var identifyView: TextView

    private val main = Handler(Looper.getMainLooper())
    private var wifiLock: WifiManager.WifiLock? = null
    private var status = ReceiverController.Status(ReceiverController.Phase.SEARCHING)
    private var streaming = false
    private var blackout = false
    private var hasStreamedThisLaunch = false
    private var infoPeekUntil = 0L
    private var lastBackPress = 0L

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        window.addFlags(WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON)
        setContentView(R.layout.activity_main)
        settings = ReceiverSettings(this)
        black = findViewById(R.id.black)
        info = findViewById(R.id.info)
        nameView = findViewById(R.id.name)
        statusView = findViewById(R.id.status)
        pinView = findViewById(R.id.pin)
        addressView = findViewById(R.id.address)
        diagView = findViewById(R.id.diag)
        identifyView = findViewById(R.id.identify)

        @Suppress("DEPRECATION")
        val display = if (Build.VERSION.SDK_INT >= 30) display else windowManager.defaultDisplay
        controller = ReceiverController(applicationContext, settings, display, this)

        findViewById<SurfaceView>(R.id.video).holder.addCallback(object : SurfaceHolder.Callback {
            override fun surfaceCreated(holder: SurfaceHolder) = controller.decoder.setSurface(holder.surface).let {}
            override fun surfaceChanged(holder: SurfaceHolder, format: Int, width: Int, height: Int) {}
            override fun surfaceDestroyed(holder: SurfaceHolder) = controller.decoder.setSurface(null).let {}
        })
        render()
    }

    override fun onStart() {
        super.onStart()
        goImmersive()
        acquireWifiLock()
        controller.start()
        main.post(tick)
    }

    override fun onStop() {
        main.removeCallbacks(tick)
        controller.stop()
        wifiLock?.let { if (it.isHeld) it.release() }
        super.onStop()
    }

    override fun onDestroy() {
        controller.decoder.shutdown()
        super.onDestroy()
    }

    override fun onWindowFocusChanged(hasFocus: Boolean) {
        super.onWindowFocusChanged(hasFocus)
        if (hasFocus) goImmersive()
    }

    /** Wi-Fi power saving adds tens of ms of jitter; hold the radio in its low-latency mode. */
    private fun acquireWifiLock() {
        if (wifiLock?.isHeld == true) return
        val wm = applicationContext.getSystemService(Context.WIFI_SERVICE) as WifiManager
        @Suppress("DEPRECATION")
        val mode = if (Build.VERSION.SDK_INT >= 29) WifiManager.WIFI_MODE_FULL_LOW_LATENCY else WifiManager.WIFI_MODE_FULL_HIGH_PERF
        wifiLock = wm.createWifiLock(mode, "pm-receiver").apply { setReferenceCounted(false); acquire() }
    }

    @Suppress("DEPRECATION")
    private fun goImmersive() {
        if (Build.VERSION.SDK_INT >= 30) {
            window.setDecorFitsSystemWindows(false)
            window.insetsController?.let {
                it.hide(WindowInsets.Type.systemBars())
                it.systemBarsBehavior = WindowInsetsController.BEHAVIOR_SHOW_TRANSIENT_BARS_BY_SWIPE
            }
        } else {
            window.decorView.systemUiVisibility = (View.SYSTEM_UI_FLAG_FULLSCREEN or View.SYSTEM_UI_FLAG_HIDE_NAVIGATION or
                View.SYSTEM_UI_FLAG_IMMERSIVE_STICKY or View.SYSTEM_UI_FLAG_LAYOUT_STABLE or
                View.SYSTEM_UI_FLAG_LAYOUT_HIDE_NAVIGATION or View.SYSTEM_UI_FLAG_LAYOUT_FULLSCREEN)
        }
    }

    // --- controller callbacks (main thread) ---

    override fun onStatus(status: ReceiverController.Status) {
        this.status = status
        render()
    }

    override fun onStreaming(streaming: Boolean) {
        this.streaming = streaming
        if (streaming) hasStreamedThisLaunch = true
        render()
    }

    override fun onCommand(command: JSONObject) {
        when (command.optString("cmd")) {
            "blackout" -> { blackout = command.optBoolean("on"); render() }
            "identify" -> identify(command.optString("label", ""), command.optInt("seconds", 5))
            "rename" -> render()
        }
    }

    private val tick = object : Runnable {
        override fun run() {
            if (infoPeekUntil != 0L && System.currentTimeMillis() > infoPeekUntil) { infoPeekUntil = 0; render() }
            diagView.text = controller.stats.lastSummary
            main.postDelayed(this, 1000)
        }
    }

    /** Decides what is on screen. Live video shows nothing but video. */
    private fun render() {
        val pairing = status.phase == ReceiverController.Phase.PAIRING
        val peeking = infoPeekUntil > System.currentTimeMillis()
        black.visibility = if (streaming && !blackout) View.GONE else View.VISIBLE
        val idleInfo = !streaming && settings.showInfoWhenIdle && !hasStreamedThisLaunch
        info.visibility = if (pairing || peeking || idleInfo) View.VISIBLE else View.GONE
        // While peeking over live video, dim the card's background so it stays readable.
        info.setBackgroundColor(if (streaming && peeking) 0xCC000000.toInt() else 0)

        nameView.text = settings.name
        statusView.text = buildString {
            append(status.detail)
            if (status.studioName.isNotEmpty() && status.phase != ReceiverController.Phase.SEARCHING) {
                append("\nStudio: ").append(status.studioName)
            }
            if (blackout) append("\nBlackout is on")
        }
        pinView.visibility = if (pairing) View.VISIBLE else View.GONE
        pinView.text = status.pin.chunked(3).joinToString(" ")
        val addrs = ReceiverController.localAddresses().joinToString(", ").ifEmpty { "no network" }
        val manual = settings.manualAddress.ifEmpty { "automatic" }
        addressView.text = "This projector: $addrs   ·   Studio address: $manual"
    }

    private fun identify(label: String, seconds: Int) {
        val text = label.ifEmpty { settings.name }
        identifyView.text = text
        identifyView.visibility = View.VISIBLE
        val end = System.currentTimeMillis() + seconds.coerceIn(1, 30) * 1000L
        var on = true
        main.post(object : Runnable {
            override fun run() {
                if (System.currentTimeMillis() > end) { identifyView.visibility = View.GONE; return }
                identifyView.setBackgroundColor(if (on) 0xFFFFFFFF.toInt() else 0xFF000000.toInt())
                identifyView.setTextColor(if (on) 0xFF000000.toInt() else 0xFFFFFFFF.toInt())
                on = !on
                main.postDelayed(this, 300)
            }
        })
    }

    // --- remote control ---

    override fun onKeyDown(keyCode: Int, event: KeyEvent): Boolean {
        when (keyCode) {
            KeyEvent.KEYCODE_DPAD_CENTER, KeyEvent.KEYCODE_ENTER, KeyEvent.KEYCODE_NUMPAD_ENTER,
            KeyEvent.KEYCODE_BUTTON_A, KeyEvent.KEYCODE_MENU, KeyEvent.KEYCODE_SETTINGS -> {
                if (info.visibility == View.VISIBLE || keyCode == KeyEvent.KEYCODE_MENU) showSettings()
                else { infoPeekUntil = System.currentTimeMillis() + 10_000; render() }
                return true
            }
            KeyEvent.KEYCODE_INFO, KeyEvent.KEYCODE_DPAD_UP, KeyEvent.KEYCODE_DPAD_DOWN -> {
                infoPeekUntil = System.currentTimeMillis() + 10_000; render(); return true
            }
        }
        return super.onKeyDown(keyCode, event)
    }

    @Deprecated("Back handling for API < 33 and TV remotes")
    override fun onBackPressed() {
        // A stray Back press must not end a show: require two within two seconds.
        val now = System.currentTimeMillis()
        if (now - lastBackPress < 2000) {
            @Suppress("DEPRECATION") super.onBackPressed()
        } else {
            lastBackPress = now
            Toast.makeText(this, R.string.back_again, Toast.LENGTH_SHORT).show()
        }
    }

    private fun showSettings() {
        val canBoot = Build.VERSION.SDK_INT < 29 || Settings.canDrawOverlays(this)
        val items = arrayOf(
            "Rename projector (${settings.name})",
            "Studio address (${settings.manualAddress.ifEmpty { "automatic" }})",
            "Show info when idle: ${if (settings.showInfoWhenIdle) "on" else "off"}",
            "Start on boot: ${if (settings.startOnBoot) "on" else "off"}" +
                if (settings.startOnBoot && !canBoot) " (needs permission, see guide)" else "",
            "Forget paired studios (${settings.pairedStudios().size})",
            "Decoder capabilities",
            "Exit receiver",
        )
        AlertDialog.Builder(this)
            .setTitle("ParticleMapper Receiver ${BuildConfigVersion.NAME}")
            .setItems(items) { _, which ->
                when (which) {
                    0 -> prompt("Projector name", settings.name, InputType.TYPE_CLASS_TEXT) {
                        settings.name = it; controller.sendName(settings.name); render()
                    }
                    1 -> prompt("Studio address (IP or IP:port, empty = automatic)", settings.manualAddress,
                        InputType.TYPE_CLASS_TEXT or InputType.TYPE_TEXT_VARIATION_URI) {
                        settings.manualAddress = it; controller.restart(); render()
                    }
                    2 -> { settings.showInfoWhenIdle = !settings.showInfoWhenIdle; render() }
                    3 -> toggleBoot()
                    4 -> confirm("Forget all paired studios? You will need to pair again with a PIN.") {
                        settings.forgetAll(); controller.restart()
                    }
                    5 -> showCaps()
                    6 -> finish()
                }
            }
            .show()
    }

    private fun toggleBoot() {
        settings.startOnBoot = !settings.startOnBoot
        if (settings.startOnBoot && Build.VERSION.SDK_INT >= 29 && !Settings.canDrawOverlays(this)) {
            // Android 10+ only lets an app open itself at boot if it may draw over other apps.
            // Many TV builds hide this screen; then it can only be granted with adb (docs/SIDELOADING.md).
            try {
                startActivity(Intent(Settings.ACTION_MANAGE_OVERLAY_PERMISSION, Uri.parse("package:$packageName")))
            } catch (_: Exception) {
                AlertDialog.Builder(this).setTitle("Start on boot")
                    .setMessage("This TV has no screen for the \"display over other apps\" permission. Grant it from a computer:\n\n" +
                        "adb shell appops set $packageName SYSTEM_ALERT_WINDOW allow")
                    .setPositiveButton(android.R.string.ok, null).show()
            }
        }
    }

    private fun showCaps() {
        val text = DecoderCaps.all.joinToString("\n\n") {
            "${it.codec.uppercase()}: ${it.name}\nhardware ${it.hardware} · low-latency mode ${it.lowLatency}\n" +
                "max ${it.maxWidth}×${it.maxHeight} · 1080p up to ${it.fps1080} fps · 2160p up to ${it.fps2160} fps"
        }.ifEmpty { "No H.264 or HEVC decoder found." }
        AlertDialog.Builder(this).setTitle("Decoders (as reported by the device)")
            .setMessage(text + "\n\nDevice ID: ${settings.deviceId}")
            .setPositiveButton(android.R.string.ok, null).show()
    }

    private fun prompt(title: String, value: String, inputType: Int, done: (String) -> Unit) {
        val edit = EditText(this).apply { setText(value); this.inputType = inputType; setSingleLine(); selectAll() }
        AlertDialog.Builder(this).setTitle(title).setView(edit)
            .setPositiveButton(android.R.string.ok) { _, _ -> done(edit.text.toString()) }
            .setNegativeButton(android.R.string.cancel, null).show()
    }

    private fun confirm(message: String, yes: () -> Unit) {
        AlertDialog.Builder(this).setMessage(message)
            .setPositiveButton(android.R.string.ok) { _, _ -> yes() }
            .setNegativeButton(android.R.string.cancel, null).show()
    }
}
