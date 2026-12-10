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

    @Volatile private var adbListening = false

    /**
     * Helper status (pid, sdk, inject, panel, audio), refreshed in the background; null = not
     * running. A helper that ought to run (set up this boot, not stopped here) is started again
     * on the way, when this app can (see [revive]).
     */
    fun status(ctx: Context): JSONObject? {
        val now = System.currentTimeMillis()
        if (now - checkedAt > 3000) {
            checkedAt = now
            val app = ctx.applicationContext
            thread(isDaemon = true) {
                cached = ping(app)
                adbListening = AdbLocal.listening()
                if (cached == null && adbListening && keepUnplugged(app) && adbAllowed(app)) revive(app)
            }
        }
        return cached
    }

    /** adb over TCP is on (a PC turned it on for [keepUnplugged]), as last checked by [status]. */
    val adbTcp get() = adbListening

    /** [directState] as told to the user and to other devices, plus "standby": not running right
     *  now, but this app starts it again the moment it's needed. */
    fun reportedState(ctx: Context, running: JSONObject?): String {
        val st = directState(ctx, running)
        val ready = adbListening && keepUnplugged(ctx) && adbAllowed(ctx)
        return if ((st == "stopped" || st == "updated") && ready) "standby" else st
    }

    /** Asks the helper directly (blocks up to ~2 s); null = not running. */
    fun ping(ctx: Context? = null): JSONObject? = try {
        Socket().use { s ->
            s.connect(InetSocketAddress("127.0.0.1", ShellMain.PORT), 400)
            s.soTimeout = 1500
            s.getOutputStream().write("HELLO {\"ch\":\"ping\"}\n".toByteArray())
            val line = VideoStream.readLine(s.getInputStream())
            if (line.startsWith("OK ")) JSONObject(line.substring(3)) else null
        }
    } catch (_: Exception) {
        null
    }?.also { if (ctx != null) remember(ctx) }

    fun quit(ctx: Context) {
        prefs(ctx).edit().putBoolean("stopped_here", true).apply()
        open(ctx, "quit", JSONObject())?.first?.close()
        cached = null
    }

    // Keeping direct access after the cable comes out (until the phone restarts): the
    // PC turns on adb over TCP during the wired setup, and this app restarts the helper
    // through it whenever adbd took it along (see AdbLocal).

    /** The user's choice (on unless turned off): the PC reads it before turning on adb over TCP. */
    fun keepUnplugged(ctx: Context) = prefs(ctx).getBoolean("keep_unplugged", true)

    fun setKeepUnplugged(ctx: Context, on: Boolean) {
        prefs(ctx).edit().putBoolean("keep_unplugged", on).apply()
    }

    /** This app's adb key was allowed here, so it can start the helper itself. */
    fun adbAllowed(ctx: Context) = prefs(ctx).getBoolean("adb_allowed", false)

    @Volatile private var revivedAt = 0L

    /** The helper, running - started again first if it ought to run and this app can (blocks up to ~4 s). */
    fun ensure(ctx: Context): JSONObject? = ping(ctx) ?: if (revive(ctx)) cached else null

    /**
     * Starts the helper again through the phone's own adb, the way the PC does: after
     * adbd took it along (unplugging restarts adbd on many phones), after an update the
     * helper couldn't follow, after Android closed it. [askUser]: this app's key may still
     * need the user's OK (the phone shows its "Allow USB debugging?" prompt).
     * Blocks up to ~4 s (a minute when asking); true when the helper runs.
     */
    @Synchronized
    fun revive(ctx: Context, askUser: Boolean = false): Boolean {
        ping(ctx)?.let {
            cached = it
            if (!askUser || adbAllowed(ctx)) return true
        }
        if (!keepUnplugged(ctx) || !allowControl(ctx)) return false
        if (!askUser) {
            if (!adbAllowed(ctx)) return false
            val st = directState(ctx, null)
            if (st != "stopped" && st != "updated") return false
            val now = android.os.SystemClock.elapsedRealtime()
            if (now - revivedAt < 15_000) return false // it just failed: don't hammer adbd
            revivedAt = now
        }
        val q = { s: String -> "'" + s.replace("'", "'\\''") + "'" }
        // `trap '' HUP` first: adbd may run this on a terminal (it does for this plain
        // "shell:" request on an API 37 emulator), and the shell exits right after starting the
        // helper - the hang-up that follows would end the helper before `setsid` takes it
        // out of that terminal's session (tested: 0 of 6 survive without it, 6 of 6 with).
        val start = if (ping() != null) "echo running" else
            "trap '' HUP; CLASSPATH=${q(ctx.applicationInfo.sourceDir)} setsid app_process /system/bin " +
                "--nice-name=ecosystem_shell com.example.my_ecosystem.ShellMain ${q(token(ctx))} " +
                "${q(ctx.packageName)} > /data/local/tmp/ecosystem_shell.log 2>&1 < /dev/null &"
        val (res, detail) = AdbLocal.shell(ctx, start, askUser)
        android.util.Log.i("Ecosystem", "direct access restart: $res $detail")
        when (res) {
            AdbLocal.Result.OK -> prefs(ctx).edit().putBoolean("adb_allowed", true).apply()
            AdbLocal.Result.NOT_ALLOWED -> prefs(ctx).edit().putBoolean("adb_allowed", false).apply()
            else -> {}
        }
        if (res != AdbLocal.Result.OK) return false
        for (i in 0 until 20) {
            ping(ctx)?.let {
                cached = it
                checkedAt = System.currentTimeMillis()
                return true
            }
            Thread.sleep(200)
        }
        return false
    }

    // Remembering that the helper ran lets "not running" say why, instead of
    // always "plug it in": the phone restarted, the app was updated, ...

    private fun bootCount(ctx: Context): Int =
        Settings.Global.getInt(ctx.contentResolver, Settings.Global.BOOT_COUNT, -1)

    private fun bootTime(): Long = System.currentTimeMillis() - android.os.SystemClock.elapsedRealtime()

    private fun remember(ctx: Context) {
        val p = prefs(ctx)
        val boot = bootCount(ctx)
        val apk = ctx.applicationInfo.sourceDir
        val same = p.getInt("seen_boot", -2) == boot && p.getString("seen_apk", null) == apk &&
            Math.abs(p.getLong("seen_boot_time", 0) - bootTime()) < 120_000 && !p.getBoolean("stopped_here", false)
        if (same) return
        p.edit().putInt("seen_boot", boot).putLong("seen_boot_time", bootTime()).putString("seen_apk", apk)
            .putLong("seen_at", System.currentTimeMillis()).putBoolean("stopped_here", false).apply()
    }

    /**
     * Direct access on this phone, for messages on both sides:
     *  - on: the helper runs (given its [ping] / [status] result)
     *  - off: control by paired devices is turned off here, so no PC starts it
     *  - never: no PC has started it yet
     *  - restarted: it ran, but the phone restarted since (a PC must start it again)
     *  - updated: the app was updated and the helper couldn't follow
     *  - stopped_here: turned off in the app
     *  - stopped: it ran during this boot and something closed it
     */
    fun directState(ctx: Context, running: JSONObject?): String {
        if (running != null) return "on"
        if (!allowControl(ctx)) return "off"
        val p = prefs(ctx)
        if (p.getLong("seen_at", 0L) == 0L) return "never"
        val boot = bootCount(ctx)
        val restarted = if (boot >= 0 && p.getInt("seen_boot", -2) >= 0) p.getInt("seen_boot", -2) != boot
        else Math.abs(p.getLong("seen_boot_time", 0) - bootTime()) > 120_000
        return when {
            restarted -> "restarted"
            p.getBoolean("stopped_here", false) -> "stopped_here"
            p.getString("seen_apk", null) != ctx.applicationInfo.sourceDir -> "updated"
            else -> "stopped"
        }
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
        val c = MatrixCursor(arrayOf("token", "apk", "pkg", "sdk", "control", "a11y", "keep", "adb_allowed"))
        c.addRow(arrayOf<Any>(
            ShellLink.token(ctx), ctx.applicationInfo.sourceDir, ctx.packageName, Build.VERSION.SDK_INT,
            if (ShellLink.allowControl(ctx)) 1 else 0,
            "${ctx.packageName}/${InputService::class.java.name}",
            if (ShellLink.keepUnplugged(ctx)) 1 else 0,
            if (ShellLink.adbAllowed(ctx)) 1 else 0,
        ))
        return c
    }

    /**
     * `content call --uri content://com.example.my_ecosystem.direct --method keep`: the PC,
     * having turned on adb over TCP, asks the app to get its own adb key allowed (the phone
     * shows its prompt while the user is at the cable), so it can restart the helper later.
     */
    override fun call(method: String, arg: String?, extras: android.os.Bundle?): android.os.Bundle? {
        val uid = Binder.getCallingUid()
        if (uid != 2000 && uid != 0) return null
        val ctx = context?.applicationContext ?: return null
        if (method == "keep" && ShellLink.keepUnplugged(ctx) && !ShellLink.adbAllowed(ctx)) {
            thread(isDaemon = true) { ShellLink.revive(ctx, askUser = true) }
        }
        return android.os.Bundle().apply { putBoolean("allowed", ShellLink.adbAllowed(ctx)) }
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
