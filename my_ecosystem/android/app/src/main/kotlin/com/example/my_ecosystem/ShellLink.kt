package com.example.my_ecosystem

import android.content.ContentProvider
import android.content.ContentValues
import android.content.Context
import android.content.Intent
import android.database.Cursor
import android.database.MatrixCursor
import android.graphics.PixelFormat
import android.net.Uri
import android.net.wifi.WifiManager
import android.os.Binder
import android.os.Build
import android.os.Handler
import android.os.Looper
import android.os.PowerManager
import android.provider.Settings
import android.view.View
import android.view.WindowManager
import org.json.JSONObject
import java.io.IOException
import java.net.InetSocketAddress
import java.net.Socket
import java.security.SecureRandom
import kotlin.concurrent.thread

/**
 * The app's side of "direct access": talks to [ShellMain] (the helper a paired
 * PC starts over USB once per boot) when it runs, so sessions need no prompt.
 */
object ShellLink {
    private const val PREFS = "ecosystem_direct"

    @Volatile private var cached: JSONObject? = null
    @Volatile private var checkedAt = 0L

    fun prefs(ctx: Context) = ctx.getSharedPreferences(PREFS, Context.MODE_PRIVATE)

    /** Secret shared with the helper: the PC reads it over adb (shell only) and starts the helper with it. */
    @Synchronized
    fun token(ctx: Context): String {
        val p = prefs(ctx)
        p.getString("token", null)?.let { return it }
        val t = ByteArray(24).also { SecureRandom().nextBytes(it) }.joinToString("") { "%02x".format(it) }
        p.edit().putString("token", t).apply()
        return t
    }

    fun allowControl(ctx: Context) = prefs(ctx).getBoolean("allow_control", true)

    fun setAllowControl(ctx: Context, on: Boolean) {
        prefs(ctx).edit().putBoolean("allow_control", on).apply()
        if (!on) thread(isDaemon = true) { quit(ctx) }
    }

    /** Opens a helper channel (`video` / `control`); null when the helper isn't running. */
    fun open(ctx: Context, ch: String, hello: JSONObject): Pair<Socket, String>? {
        val s = Socket()
        try {
            s.connect(InetSocketAddress("127.0.0.1", ShellMain.PORT), 400)
        } catch (_: IOException) {
            s.close()
            return null
        }
        return try {
            s.tcpNoDelay = true
            s.soTimeout = 8000
            val h = JSONObject(hello.toString()).put("token", token(ctx)).put("ch", ch)
            s.getOutputStream().write("HELLO $h\n".toByteArray())
            val line = VideoStream.readLine(s.getInputStream()) // unbuffered: nothing after the line is consumed
            s.soTimeout = 0
            if (line.startsWith("OK")) Pair(s, line) else {
                s.close()
                null
            }
        } catch (_: Exception) {
            s.close()
            null
        }
    }

    /** Helper status (pid, sdk, inject, panel), refreshed in the background; null = not running. */
    fun status(): JSONObject? {
        val now = System.currentTimeMillis()
        if (now - checkedAt > 3000) {
            checkedAt = now
            thread(isDaemon = true) { cached = ping() }
        }
        return cached
    }

    fun ping(): JSONObject? = try {
        Socket().use { s ->
            s.connect(InetSocketAddress("127.0.0.1", ShellMain.PORT), 400)
            s.soTimeout = 1500
            s.getOutputStream().write("HELLO {\"ch\":\"ping\"}\n".toByteArray())
            val line = VideoStream.readLine(s.getInputStream())
            if (line.startsWith("OK ")) JSONObject(line.substring(3)) else null
        }
    } catch (_: Exception) {
        null
    }

    fun quit(ctx: Context) {
        open(ctx, "quit", JSONObject())?.first?.close()
        cached = null
    }
}

/**
 * Lets the PC's Ecosystem read what it needs to start the helper - over adb
 * only: the caller must be the `shell` user (or root). Ordinary apps get nothing.
 *
 *     adb shell content query --uri content://com.example.my_ecosystem.direct/info
 */
class DirectInfoProvider : ContentProvider() {
    override fun onCreate() = true

    override fun query(uri: Uri, projection: Array<out String>?, selection: String?, args: Array<out String>?, sort: String?): Cursor? {
        val uid = Binder.getCallingUid()
        if (uid != 2000 && uid != 0) return null
        val ctx = context ?: return null
        val c = MatrixCursor(arrayOf("token", "apk", "pkg", "sdk", "control", "a11y"))
        c.addRow(arrayOf<Any>(
            ShellLink.token(ctx), ctx.applicationInfo.sourceDir, ctx.packageName, Build.VERSION.SDK_INT,
            if (ShellLink.allowControl(ctx)) 1 else 0,
            "${ctx.packageName}/${InputService::class.java.name}",
        ))
        return c
    }

    override fun getType(uri: Uri): String? = null
    override fun insert(uri: Uri, values: ContentValues?): Uri? = null
    override fun delete(uri: Uri, selection: String?, args: Array<out String>?) = 0
    override fun update(uri: Uri, values: ContentValues?, selection: String?, args: Array<out String>?) = 0
}

/** Keeps the screen awake and Wi-Fi responsive while this phone is being viewed. */
object SessionLocks {
    private var count = 0
    private var wake: PowerManager.WakeLock? = null
    private var wifi: WifiManager.WifiLock? = null

    @Synchronized
    fun acquire(ctx: Context) {
        if (count++ > 0) return
        try {
            val pm = ctx.getSystemService(PowerManager::class.java)
            @Suppress("DEPRECATION")
            // ACQUIRE_CAUSES_WAKEUP: a phone asleep in a pocket lights up for the viewer
            wake = pm.newWakeLock(
                PowerManager.SCREEN_DIM_WAKE_LOCK or PowerManager.ACQUIRE_CAUSES_WAKEUP or PowerManager.ON_AFTER_RELEASE,
                "ecosystem:viewed",
            )
                .apply { setReferenceCounted(false); acquire(6 * 60 * 60 * 1000L) }
        } catch (_: Exception) {
        }
        wifi = lowLatencyWifi(ctx, "ecosystem:host")
    }

    @Synchronized
    fun release() {
        if (count == 0 || --count > 0) return
        try { wake?.release() } catch (_: Exception) {}
        try { wifi?.release() } catch (_: Exception) {}
        wake = null
        wifi = null
    }

    /** Wi-Fi without power-save naps (they add 50-300 ms to every packet). */
    fun lowLatencyWifi(ctx: Context, tag: String): WifiManager.WifiLock? = try {
        val wm = ctx.applicationContext.getSystemService(WifiManager::class.java)
        @Suppress("DEPRECATION")
        val mode = if (Build.VERSION.SDK_INT >= 29) WifiManager.WIFI_MODE_FULL_LOW_LATENCY else WifiManager.WIFI_MODE_FULL_HIGH_PERF
        wm.createWifiLock(mode, tag).apply { setReferenceCounted(false); acquire() }
    } catch (_: Exception) {
        null
    }
}

/**
 * Starting an activity from the background is allowed while the app shows an
 * overlay window. With "Display over other apps" granted, a 1-pixel invisible
 * overlay lets the screen-capture request start without the user opening the app.
 */
object Overlay {
    private val main = Handler(Looper.getMainLooper())

    fun canUse(ctx: Context) = Build.VERSION.SDK_INT < 23 || Settings.canDrawOverlays(ctx)

    fun launch(ctx: Context, intent: Intent) {
        main.post {
            val wm = ctx.getSystemService(WindowManager::class.java)
            val v = View(ctx)
            @Suppress("DEPRECATION")
            val type = if (Build.VERSION.SDK_INT >= 26) WindowManager.LayoutParams.TYPE_APPLICATION_OVERLAY
            else WindowManager.LayoutParams.TYPE_PHONE
            val lp = WindowManager.LayoutParams(
                1, 1, type,
                WindowManager.LayoutParams.FLAG_NOT_FOCUSABLE or WindowManager.LayoutParams.FLAG_NOT_TOUCHABLE or
                    WindowManager.LayoutParams.FLAG_LAYOUT_NO_LIMITS,
                PixelFormat.TRANSLUCENT,
            )
            var added = false
            try {
                wm.addView(v, lp)
                added = true
            } catch (_: Exception) {
            }
            main.postDelayed({
                try {
                    ctx.startActivity(intent)
                } catch (_: Exception) {
                }
            }, if (added) 120 else 0)
            if (added) main.postDelayed({
                try {
                    wm.removeView(v)
                } catch (_: Exception) {
                }
            }, 4000)
        }
    }
}
