package com.particlemapper.receiver

import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.util.Log

/**
 * Opens the receiver after the projector boots, if "Start on boot" is on. On Android 10+ the
 * system only allows this when the app holds "display over other apps" (SYSTEM_ALERT_WINDOW);
 * without it the launch is silently blocked. See docs/SIDELOADING.md.
 */
class BootReceiver : BroadcastReceiver() {
    override fun onReceive(context: Context, intent: Intent) {
        val action = intent.action ?: return
        if (action != Intent.ACTION_BOOT_COMPLETED && action != "android.intent.action.QUICKBOOT_POWERON") return
        if (!ReceiverSettings(context).startOnBoot) return
        try {
            context.startActivity(Intent(context, MainActivity::class.java).addFlags(Intent.FLAG_ACTIVITY_NEW_TASK))
        } catch (e: Exception) {
            Log.w("PMBoot", "could not start at boot: $e")
        }
    }
}
