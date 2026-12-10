package com.example.my_ecosystem

import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent

/**
 * Brings Ecosystem back in the background after the phone restarts or the app
 * is updated (Android stops it for an update), if it was running before - so
 * paired devices can reach the phone without anyone opening the app.
 */
class BootReceiver : BroadcastReceiver() {
    override fun onReceive(context: Context, intent: Intent) {
        when (intent.action) {
            Intent.ACTION_BOOT_COMPLETED, Intent.ACTION_MY_PACKAGE_REPLACED, "android.intent.action.QUICKBOOT_POWERON" -> {
                if (!NodeService.wanted(context)) return
                try {
                    NodeService.start(context)
                } catch (_: Exception) {
                    // Android refused a background start (rare for these broadcasts): the app starts it when opened.
                }
            }
        }
    }
}
