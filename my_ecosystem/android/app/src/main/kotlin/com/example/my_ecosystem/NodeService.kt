package com.example.my_ecosystem

import android.app.Activity
import android.app.AppOpsManager
import android.app.Notification
import android.app.NotificationManager
import android.app.PendingIntent
import android.app.Service
import android.content.Context
import android.content.Intent
import android.content.pm.ServiceInfo
import android.hardware.display.DisplayManager
import android.hardware.display.VirtualDisplay
import android.media.projection.MediaProjection
import android.media.projection.MediaProjectionConfig
import android.media.projection.MediaProjectionManager
import android.os.Build
import android.os.Bundle
import android.os.Handler
import android.os.IBinder
import android.os.Looper
import android.view.Surface

/**
 * Foreground service: keeps the Ecosystem engine (and so the Dart node)
 * running while the app is closed, and owns the screen-capture session.
 */
class NodeService : Service() {
    override fun onBind(intent: Intent?): IBinder? = null

    // Keeps Wi-Fi awake while the screen is off, so paired devices can still
    // reach this phone (many phones otherwise drop off the network when idle).
    private var wifiLock: android.net.wifi.WifiManager.WifiLock? = null

    override fun onCreate() {
        super.onCreate()
        instance = this
        Shared.channels(this)
        try {
            val wm = applicationContext.getSystemService(android.net.wifi.WifiManager::class.java)
            @Suppress("DEPRECATION")
            wifiLock = wm.createWifiLock(android.net.wifi.WifiManager.WIFI_MODE_FULL_HIGH_PERF, "ecosystem:reachable")
                .apply { setReferenceCounted(false); acquire() }
        } catch (_: Exception) {
        }
    }

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        // Restarted by Android after the process was killed: bring the engine back.
        EngineHolder.ensure(this)
        when (intent?.action) {
            ACTION_PROJECTION -> {
                val code = intent.getIntExtra("code", 0)
                @Suppress("DEPRECATION")
                val data: Intent? = if (Build.VERSION.SDK_INT >= 33) intent.getParcelableExtra("data", Intent::class.java)
                else intent.getParcelableExtra("data")
                // Android 14+: the service must be a mediaProjection FGS *before* getMediaProjection().
                promote(projection = true)
                if (data != null) Projection.start(this, code, data)
                Projection.clearConsentNotification(this)
            }
            ACTION_STOP_CAPTURE -> {
                Projection.stop()
                promote(projection = false)
            }
            else -> promote(projection = Projection.active)
        }
        return START_STICKY
    }

    private fun promote(projection: Boolean) {
        val n = notification(if (projection) "Sharing this screen with your device" else "")
        if (Build.VERSION.SDK_INT >= 29) {
            var type = ServiceInfo.FOREGROUND_SERVICE_TYPE_CONNECTED_DEVICE
            if (projection) type = type or ServiceInfo.FOREGROUND_SERVICE_TYPE_MEDIA_PROJECTION
            try {
                startForeground(NOTE_ID, n, type)
            } catch (e: Exception) {
                startForeground(NOTE_ID, n, ServiceInfo.FOREGROUND_SERVICE_TYPE_CONNECTED_DEVICE)
            }
        } else {
            startForeground(NOTE_ID, n)
        }
    }

    private fun notification(text: String): Notification {
        // Tapping the "running" notification opens its channel settings so it can be
        // switched off; the service keeps running without it.
        val target = if (Build.VERSION.SDK_INT >= 26 && !projection(text)) {
            Intent(android.provider.Settings.ACTION_CHANNEL_NOTIFICATION_SETTINGS)
                .putExtra(android.provider.Settings.EXTRA_APP_PACKAGE, packageName)
                .putExtra(android.provider.Settings.EXTRA_CHANNEL_ID, Shared.CH_SERVICE)
                .addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
        } else {
            Intent(this, MainActivity::class.java).addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
        }
        val open = PendingIntent.getActivity(this, 0, target, PendingIntent.FLAG_IMMUTABLE or PendingIntent.FLAG_UPDATE_CURRENT)
        val b = if (Build.VERSION.SDK_INT >= 26) Notification.Builder(this, Shared.CH_SERVICE) else
            @Suppress("DEPRECATION") Notification.Builder(this)
        b.setContentTitle(if (projection(text)) "Ecosystem" else "Ecosystem is active")
            .setContentText(if (projection(text)) text else "Tap to hide this notification")
            .setSmallIcon(R.drawable.ic_stat_ecosystem)
            .setContentIntent(open)
            .setOngoing(true)
        if (Projection.active) {
            val stop = PendingIntent.getService(
                this, 1, Intent(this, NodeService::class.java).setAction(ACTION_STOP_CAPTURE),
                PendingIntent.FLAG_IMMUTABLE,
            )
            @Suppress("DEPRECATION")
            b.addAction(Notification.Action.Builder(null, "Stop sharing", stop).build())
        }
        return b.build()
    }

    private fun projection(text: String) = text.startsWith("Sharing")

    fun refresh() {
        getSystemService(NotificationManager::class.java)
            .notify(NOTE_ID, notification(if (Projection.active) "Sharing this screen with your device" else ""))
    }

    override fun onDestroy() {
        try { wifiLock?.release() } catch (_: Exception) {}
        wifiLock = null
        instance = null
        super.onDestroy()
    }

    companion object {
        const val NOTE_ID = 4780
        const val ACTION_PROJECTION = "eco.PROJECTION"
        const val ACTION_STOP_CAPTURE = "eco.STOP_CAPTURE"

        @Volatile
        var instance: NodeService? = null

        fun start(context: Context) {
            val i = Intent(context, NodeService::class.java)
            if (Build.VERSION.SDK_INT >= 26) context.startForegroundService(i) else context.startService(i)
        }

        fun stop(context: Context) {
            context.stopService(Intent(context, NodeService::class.java))
        }
    }
}

/** The MediaProjection of this session and its single VirtualDisplay. */
object Projection {
    @Volatile
    var mp: MediaProjection? = null
    private var vd: VirtualDisplay? = null
    @Volatile
    var denied = false
    @Volatile
    var requested = 0L
    private val main = Handler(Looper.getMainLooper())
    private var users = 0
    private val idleStop = Runnable { if (users == 0 && autoConsent(ScreenHost.app)) stopCapture(ScreenHost.app) }

    val active get() = mp != null

    /**
     * True when a paired PC granted screen capture once over USB
     * (`appops set <pkg> PROJECT_MEDIA allow`): Android then skips the
     * "Start now" dialog for every later session, also after reboots.
     */
    fun autoConsent(context: Context): Boolean = try {
        val ops = context.getSystemService(AppOpsManager::class.java)
        val mode = if (Build.VERSION.SDK_INT >= 29) {
            ops.unsafeCheckOpNoThrow("android:project_media", android.os.Process.myUid(), context.packageName)
        } else {
            @Suppress("DEPRECATION")
            ops.checkOpNoThrow("android:project_media", android.os.Process.myUid(), context.packageName)
        }
        mode == AppOpsManager.MODE_ALLOWED
    } catch (_: Exception) {
        false
    }

    /** Viewers using the projection; with auto-consent it is released 20 s after the last one leaves. */
    @Synchronized
    fun users(delta: Int) {
        users = (users + delta).coerceAtLeast(0)
        main.removeCallbacks(idleStop)
        if (users == 0) main.postDelayed(idleStop, 20_000)
    }

    private fun stopCapture(context: Context) {
        try {
            context.startService(Intent(context, NodeService::class.java).setAction(NodeService.ACTION_STOP_CAPTURE))
        } catch (_: Exception) {
            stop()
        }
    }

    fun start(context: Context, code: Int, data: Intent) {
        try {
            val mpm = context.getSystemService(MediaProjectionManager::class.java)
            val p = mpm.getMediaProjection(code, data) ?: return
            // Android 14+ requires a callback before createVirtualDisplay().
            p.registerCallback(object : MediaProjection.Callback() {
                override fun onStop() {
                    release()
                    NodeService.instance?.refresh()
                    EcosystemPlugin.emit(mapOf("event" to "host", "projection" to false))
                }
            }, main)
            mp = p
            denied = false
            NodeService.instance?.refresh()
            EcosystemPlugin.emit(mapOf("event" to "host", "projection" to true))
        } catch (e: Exception) {
            denied = true
        }
    }

    /** Points the (single, reusable) virtual display at an encoder surface. */
    @Synchronized
    fun attach(surface: Surface, w: Int, h: Int, dpi: Int): Boolean {
        val p = mp ?: return false
        val existing = vd
        return try {
            if (existing == null) {
                vd = p.createVirtualDisplay(
                    "ecosystem", w, h, dpi, DisplayManager.VIRTUAL_DISPLAY_FLAG_AUTO_MIRROR, surface, null, null,
                )
            } else {
                existing.resize(w, h, dpi)
                existing.surface = surface
            }
            true
        } catch (e: Exception) {
            false
        }
    }

    @Synchronized
    fun detach(surface: Surface?) {
        val v = vd ?: return
        if (surface == null || v.surface == surface) v.surface = null
    }

    /** Re-renders the current screen into the encoder (after skipped frames). */
    @Synchronized
    fun refresh() {
        val v = vd ?: return
        val s = v.surface ?: return
        try {
            v.surface = null
            v.surface = s
        } catch (_: Exception) {
        }
    }

    @Synchronized
    private fun release() {
        try {
            vd?.release()
        } catch (_: Exception) {
        }
        vd = null
        mp = null
    }

    fun stop() {
        try {
            mp?.stop()
        } catch (_: Exception) {
        }
        release()
    }

    /**
     * Gets screen-capture consent. With auto-consent the request finishes on
     * its own (an invisible overlay makes the background start allowed);
     * otherwise the dialog opens directly when our UI is visible, or a
     * notification asks the user to tap.
     */
    fun requestConsent(context: Context, from: String) {
        val now = System.currentTimeMillis()
        if (now - requested < 15_000) return
        requested = now
        denied = false
        val intent = Intent(context, ConsentActivity::class.java).addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
        if (MainActivity.visible) {
            context.startActivity(intent)
            return
        }
        if (autoConsent(context) && Overlay.canUse(context)) {
            Overlay.launch(context, intent)
            // If this Android blocked the silent start anyway, fall back to asking.
            main.postDelayed({ if (!active) notifyConsent(context, from, intent) }, 5000)
            return
        }
        notifyConsent(context, from, intent)
    }

    private fun notifyConsent(context: Context, from: String, intent: Intent) {
        val pi = PendingIntent.getActivity(context, 7, intent, PendingIntent.FLAG_IMMUTABLE or PendingIntent.FLAG_UPDATE_CURRENT)
        val b = if (Build.VERSION.SDK_INT >= 26) Notification.Builder(context, Shared.CH_ALERTS) else
            @Suppress("DEPRECATION") Notification.Builder(context)
        val n = b.setContentTitle("$from wants to see this screen")
            .setContentText("Tap to allow. Tip: plug this phone into your PC once to skip this from now on.")
            .setSmallIcon(R.drawable.ic_stat_ecosystem)
            .setContentIntent(pi)
            .setAutoCancel(true)
            .build()
        context.getSystemService(NotificationManager::class.java).notify(4781, n)
    }

    fun clearConsentNotification(context: Context) {
        try {
            context.getSystemService(NotificationManager::class.java).cancel(4781)
        } catch (_: Exception) {
        }
    }
}

/** Invisible activity that shows Android's "Start recording / casting?" dialog. */
class ConsentActivity : Activity() {
    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        val mpm = getSystemService(MediaProjectionManager::class.java)
        val intent = if (Build.VERSION.SDK_INT >= 34) {
            mpm.createScreenCaptureIntent(MediaProjectionConfig.createConfigForDefaultDisplay())
        } else {
            mpm.createScreenCaptureIntent()
        }
        @Suppress("DEPRECATION")
        startActivityForResult(intent, 1)
    }

    @Deprecated("Deprecated in Java")
    override fun onActivityResult(requestCode: Int, resultCode: Int, data: Intent?) {
        @Suppress("DEPRECATION")
        super.onActivityResult(requestCode, resultCode, data)
        if (resultCode == RESULT_OK && data != null) {
            val i = Intent(this, NodeService::class.java)
                .setAction(NodeService.ACTION_PROJECTION)
                .putExtra("code", resultCode)
                .putExtra("data", data)
            if (Build.VERSION.SDK_INT >= 26) startForegroundService(i) else startService(i)
        } else {
            Projection.denied = true
        }
        finish()
    }
}
