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

    // Nothing here keeps the phone awake by itself: with the screen off it sleeps, and a
    // device connecting over the network wakes it (Wi-Fi hands the phone each packet meant
    // for it). Sessions and transfers hold their own locks while they run.
    //
    // "Stay reachable with the screen off" (and always while charging, where it costs no
    // battery) also keeps the processor and Wi-Fi awake: connections answer at once and
    // Remote keeps its line to the relay (it needs the processor to say it's still there).
    // Let go of below 10% unless charging.
    private var wifiLock: android.net.wifi.WifiManager.WifiLock? = null
    private var cpuLock: android.os.PowerManager.WakeLock? = null
    private var batteryLow = false
    private var plugged = false
    private val battery = object : android.content.BroadcastReceiver() {
        override fun onReceive(c: Context, i: Intent) {
            val level = i.getIntExtra(android.os.BatteryManager.EXTRA_LEVEL, -1)
            val scale = i.getIntExtra(android.os.BatteryManager.EXTRA_SCALE, 100).coerceAtLeast(1)
            val on = i.getIntExtra(android.os.BatteryManager.EXTRA_PLUGGED, 0) != 0
            val low = level >= 0 && level * 100 / scale <= LOW_BATTERY && !on
            if (low != batteryLow || on != plugged) {
                batteryLow = low
                plugged = on
                applyCpuLock()
            }
        }
    }

    // A transfer under way keeps the processor running, so it doesn't crawl with the screen off.
    private var transferLock: android.os.PowerManager.WakeLock? = null

    override fun onCreate() {
        super.onCreate()
        instance = this
        Shared.channels(this)
        try {
            registerReceiver(battery, android.content.IntentFilter(Intent.ACTION_BATTERY_CHANGED))
        } catch (_: Exception) {
        }
        applyCpuLock()
    }

    /** Whether the phone is kept awake for its devices right now (the setting, or charging). */
    val reachable get() = cpuLock != null

    fun applyCpuLock() {
        val want = (stayAwake(this) && !batteryLow) || plugged
        try {
            if (want && cpuLock == null) {
                cpuLock = getSystemService(android.os.PowerManager::class.java)
                    .newWakeLock(android.os.PowerManager.PARTIAL_WAKE_LOCK, "ecosystem:reachable")
                    .apply { setReferenceCounted(false); acquire() }
                val wm = applicationContext.getSystemService(android.net.wifi.WifiManager::class.java)
                @Suppress("DEPRECATION")
                wifiLock = wm.createWifiLock(android.net.wifi.WifiManager.WIFI_MODE_FULL_HIGH_PERF, "ecosystem:reachable")
                    .apply { setReferenceCounted(false); acquire() }
            } else if (!want && cpuLock != null) {
                try { cpuLock?.release() } catch (_: Exception) {}
                try { wifiLock?.release() } catch (_: Exception) {}
                cpuLock = null
                wifiLock = null
            }
        } catch (_: Exception) {
        }
    }

    fun transferring(on: Boolean) {
        try {
            if (on) {
                // refreshed by every report while transfers run; the timeout covers a lost "done"
                val l = transferLock ?: getSystemService(android.os.PowerManager::class.java)
                    .newWakeLock(android.os.PowerManager.PARTIAL_WAKE_LOCK, "ecosystem:transfer")
                    .apply { setReferenceCounted(false) }
                l.acquire(10 * 60 * 1000L)
                transferLock = l
            } else {
                transferLock?.release()
                transferLock = null
            }
        } catch (_: Exception) {
        }
    }

    /** Re-applies the service's types: called while the app is in front, when Android lets it add camera / microphone / location. */
    fun refreshTypes() {
        promote(Projection.active)
    }

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        // Restarted by Android after the process was killed: bring the engine back.
        EngineHolder.ensure(this)
        when (intent?.action) {
            FindHost.ACTION_STOP -> {
                FindHost.stopAll()
                promote(projection = Projection.active)
            }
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

    private fun granted(p: String) = checkSelfPermission(p) == android.content.pm.PackageManager.PERMISSION_GRANTED

    /**
     * Runs as a foreground service. With "Find this phone" on, it also asks for
     * the location / camera / microphone types its permissions allow: Android
     * grants those only while the app is in front (or, for location, with "Allow
     * all the time"), and keeps them for the service's life - that's what lets a
     * paired device find the phone later while it is locked. When Android
     * refuses a type now, the service runs without it.
     */
    private fun promote(projection: Boolean) {
        val n = notification(if (projection) "Sharing this screen with your device" else "")
        if (Build.VERSION.SDK_INT >= 29) {
            var base = ServiceInfo.FOREGROUND_SERVICE_TYPE_CONNECTED_DEVICE
            if (projection) base = base or ServiceInfo.FOREGROUND_SERVICE_TYPE_MEDIA_PROJECTION
            var find = 0
            if (FindHost.enabled(this)) {
                if (granted(android.Manifest.permission.ACCESS_FINE_LOCATION) ||
                    granted(android.Manifest.permission.ACCESS_COARSE_LOCATION)
                ) find = find or ServiceInfo.FOREGROUND_SERVICE_TYPE_LOCATION
                if (Build.VERSION.SDK_INT >= 30) {
                    if (granted(android.Manifest.permission.CAMERA)) find = find or ServiceInfo.FOREGROUND_SERVICE_TYPE_CAMERA
                    if (granted(android.Manifest.permission.RECORD_AUDIO)) find = find or ServiceInfo.FOREGROUND_SERVICE_TYPE_MICROPHONE
                }
            }
            val tries = listOf(base or find, base or (find and ServiceInfo.FOREGROUND_SERVICE_TYPE_LOCATION), base,
                ServiceInfo.FOREGROUND_SERVICE_TYPE_CONNECTED_DEVICE).distinct()
            var error: Exception? = null
            for (type in tries) {
                try {
                    startForeground(NOTE_ID, n, type)
                    types = type
                    return
                } catch (e: Exception) {
                    error = e
                }
            }
            throw error!!
        } else {
            startForeground(NOTE_ID, n)
        }
    }

    /** The foreground-service types Android accepted last. */
    @Volatile var types = 0
        private set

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
        try { cpuLock?.release() } catch (_: Exception) {}
        cpuLock = null
        try { transferLock?.release() } catch (_: Exception) {}
        transferLock = null
        try { unregisterReceiver(battery) } catch (_: Exception) {}
        instance = null
        super.onDestroy()
    }

    companion object {
        const val NOTE_ID = 4780
        const val ACTION_PROJECTION = "eco.PROJECTION"
        const val ACTION_STOP_CAPTURE = "eco.STOP_CAPTURE"
        private const val PREFS = "ecosystem_service"
        private const val LOW_BATTERY = 10 // percent: below it, not charging, the phone may sleep again

        @Volatile
        var instance: NodeService? = null

        private fun prefs(context: Context) = context.getSharedPreferences(PREFS, Context.MODE_PRIVATE)

        /** The user wants Ecosystem running in the background (so it comes back after a restart or update). */
        fun wanted(context: Context) = prefs(context).getBoolean("wanted", false)

        // Off unless chosen: on battery, the phone sleeps between connections (see above).
        fun stayAwake(context: Context) = prefs(context).getBoolean("stay_awake", false)

        fun setStayAwake(context: Context, on: Boolean) {
            prefs(context).edit().putBoolean("stay_awake", on).apply()
            instance?.applyCpuLock()
        }

        fun start(context: Context) {
            prefs(context).edit().putBoolean("wanted", true).apply()
            val i = Intent(context, NodeService::class.java)
            if (Build.VERSION.SDK_INT >= 26) context.startForegroundService(i) else context.startService(i)
        }

        fun stop(context: Context) {
            prefs(context).edit().putBoolean("wanted", false).apply()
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
            .setContentText(
                if (autoConsent(context)) "Tap to start sharing (Android needs a tap this time)."
                else "Tap to allow. Plugged into a paired PC once, this phone won’t ask again.",
            )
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
