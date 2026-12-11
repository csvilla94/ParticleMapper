package com.particlemapper.receiver

import android.content.Context
import android.os.Build
import com.particlemapper.receiver.net.PairingStore
import com.particlemapper.receiver.proto.hex
import com.particlemapper.receiver.proto.unhex
import org.json.JSONObject
import java.util.UUID

/** Persistent identity, name, preferences and pairing tokens (SharedPreferences). */
// Tokens are written with commit() on purpose: a pairing must survive an immediate power-off.
@android.annotation.SuppressLint("ApplySharedPref")
class ReceiverSettings(context: Context) : PairingStore {
    private val prefs = context.getSharedPreferences("receiver", Context.MODE_PRIVATE)

    /** Generated once on first launch; survives app updates, not uninstalling. */
    val deviceId: String = prefs.getString("deviceId", null) ?: UUID.randomUUID().toString().also {
        prefs.edit().putString("deviceId", it).apply()
    }

    var name: String
        get() = prefs.getString("name", null) ?: defaultName()
        set(v) = prefs.edit().putString("name", v.trim().take(40).ifEmpty { defaultName() }).apply()

    /** "host" or "host:port"; empty = find the studio automatically. */
    var manualAddress: String
        get() = prefs.getString("manualAddress", "") ?: ""
        set(v) = prefs.edit().putString("manualAddress", v.trim()).apply()

    var showInfoWhenIdle: Boolean
        get() = prefs.getBoolean("showInfoWhenIdle", true)
        set(v) = prefs.edit().putBoolean("showInfoWhenIdle", v).apply()

    var startOnBoot: Boolean
        get() = prefs.getBoolean("startOnBoot", false)
        set(v) = prefs.edit().putBoolean("startOnBoot", v).apply()

    var lastStudioId: String
        get() = prefs.getString("lastStudioId", "") ?: ""
        set(v) = prefs.edit().putString("lastStudioId", v).apply()

    private fun tokens(): JSONObject = JSONObject(prefs.getString("tokens", "{}") ?: "{}")

    @Synchronized override fun token(studioId: String): ByteArray? =
        tokens().optString(studioId, "").takeIf { it.isNotEmpty() }?.unhex()

    @Synchronized override fun saveToken(studioId: String, token: ByteArray) {
        prefs.edit().putString("tokens", tokens().put(studioId, token.hex()).toString()).commit()
    }

    @Synchronized override fun forget(studioId: String) {
        val t = tokens(); t.remove(studioId)
        prefs.edit().putString("tokens", t.toString()).commit()
    }

    @Synchronized fun forgetAll() {
        prefs.edit().putString("tokens", "{}").putString("lastStudioId", "").commit()
    }

    @Synchronized override fun pairedStudios(): List<String> = tokens().keys().asSequence().toList()

    private fun defaultName(): String {
        val maker = Build.MANUFACTURER.replaceFirstChar { it.uppercase() }
        return if (Build.MODEL.startsWith(maker, ignoreCase = true)) Build.MODEL else "$maker ${Build.MODEL}"
    }
}
