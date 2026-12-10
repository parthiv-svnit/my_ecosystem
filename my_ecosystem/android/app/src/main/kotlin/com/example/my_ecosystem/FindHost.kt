package com.example.my_ecosystem

import android.Manifest
import android.annotation.SuppressLint
import android.app.KeyguardManager
import android.app.Notification
import android.app.NotificationManager
import android.app.PendingIntent
import android.content.Context
import android.content.Intent
import android.location.Location
import android.location.LocationListener
import android.location.LocationManager
import android.net.ConnectivityManager
import android.net.NetworkCapabilities
import android.os.BatteryManager
import android.os.Build
import android.os.Bundle
import android.os.Handler
import android.os.HandlerThread
import android.os.PowerManager
import org.json.JSONArray
import org.json.JSONObject
import java.io.InputStream
import java.io.OutputStream
import java.net.Socket

/**
 * Finding a lost phone. When the owner turned it on here ([enabled], off by
 * default), a paired device may ask where this phone is (live location), see
 * its surroundings (camera preview) or hear them (microphone) - also while it
 * is locked or idle.
 *
 * Nobody else can: the Dart node only forwards the channel from paired,
 * authenticated devices whose owner allows finding (`allow_find`), and this
 * side checks its own switch too. Every use shows a notification on this
 * phone while it lasts, with Stop, and is written to an access log that
 * Ecosystem shows.
 *
 * Channel `find` (text lines, after `OK {status}`):
 *   viewer -> phone: LOCATE (live updates), REFRESH (one fresh fix), STOP (live updates off),
 *                    RING[:off], LOCATION_ON, PING:x
 *   phone -> viewer: LOC:{lat,lng,acc,alt,speed,bearing,time,provider}, STATUS:{...}, INFO:{...}, PONG:x
 *   INFO errors: no_permission, location_off, location_failed, no_fix (with why: background |
 *   location_off | no_signal - no live fix 20 s after asking)
 * Camera: the video channel with `source: camera` (`facing`: back | front).
 * Microphone: the audio channel with `source: mic`.
 */
object FindHost {
    private const val PREFS = "ecosystem_find"
    private const val NOTE_ID = 4790
    private const val LOG_MAX = 100
    const val ACTION_STOP = "eco.STOP_FIND"

    private fun prefs(ctx: Context) = ctx.getSharedPreferences(PREFS, Context.MODE_PRIVATE)

    fun enabled(ctx: Context) = prefs(ctx).getBoolean("enabled", false)

    fun setEnabled(ctx: Context, on: Boolean) {
        prefs(ctx).edit().putBoolean("enabled", on).apply()
        if (!on) stopAll()
        NodeService.instance?.refreshTypes()
    }

    private fun allowed(ctx: Context, hello: JSONObject) = hello.optBoolean("allow_find", false) && enabled(ctx)

    private fun granted(ctx: Context, p: String) = ctx.checkSelfPermission(p) == android.content.pm.PackageManager.PERMISSION_GRANTED

    /** What finding can use on this phone right now. */
    fun can(ctx: Context): JSONObject {
        val lm = ctx.getSystemService(LocationManager::class.java)
        val on = try {
            if (Build.VERSION.SDK_INT >= 28) lm.isLocationEnabled
            else lm.isProviderEnabled(LocationManager.GPS_PROVIDER) || lm.isProviderEnabled(LocationManager.NETWORK_PROVIDER)
        } catch (_: Exception) {
            false
        }
        return JSONObject()
            .put("enabled", enabled(ctx))
            .put("location", granted(ctx, Manifest.permission.ACCESS_FINE_LOCATION) || granted(ctx, Manifest.permission.ACCESS_COARSE_LOCATION))
            .put("precise", granted(ctx, Manifest.permission.ACCESS_FINE_LOCATION))
            .put("background", Build.VERSION.SDK_INT < 29 || granted(ctx, Manifest.permission.ACCESS_BACKGROUND_LOCATION))
            .put("location_on", on)
            .put("camera", granted(ctx, Manifest.permission.CAMERA))
            .put("mic", granted(ctx, Manifest.permission.RECORD_AUDIO) && AudioStream.supported())
            .put("notifications", Build.VERSION.SDK_INT < 33 || granted(ctx, Manifest.permission.POST_NOTIFICATIONS))
    }

    // ============================================================ sessions ==

    private class Session(val peer: String, val what: String, val sock: Socket)

    private val sessions = LinkedHashMap<Int, Session>()
    private var nextId = 1

    @Synchronized
    private fun begin(ctx: Context, peer: String, what: String, sock: Socket): Int {
        val id = nextId++
        sessions[id] = Session(peer, what, sock)
        record(ctx, peer, what)
        show(ctx)
        return id
    }

    @Synchronized
    private fun end(ctx: Context, id: Int) {
        sessions.remove(id)
        show(ctx)
    }

    /** Ends every find session now (the notification's Stop, or finding turned off). */
    @Synchronized
    fun stopAll() {
        for (s in sessions.values) {
            try {
                s.sock.close()
            } catch (_: Exception) {
            }
        }
    }

    private fun show(ctx: Context) {
        val nm = ctx.getSystemService(NotificationManager::class.java)
        if (sessions.isEmpty()) {
            nm.cancel(NOTE_ID)
            return
        }
        val who = sessions.values.map { it.peer }.distinct().joinToString(", ")
        val what = sessions.values.map { it.what }.distinct()
        val title = when {
            "camera" in what -> "$who can see through this phone’s camera"
            "microphone" in what -> "$who can hear through this phone’s microphone"
            else -> "$who is locating this phone"
        }
        val stop = PendingIntent.getService(ctx, 5, Intent(ctx, NodeService::class.java).setAction(ACTION_STOP),
            PendingIntent.FLAG_IMMUTABLE)
        val open = PendingIntent.getActivity(ctx, 6, Intent(ctx, MainActivity::class.java).addFlags(Intent.FLAG_ACTIVITY_NEW_TASK),
            PendingIntent.FLAG_IMMUTABLE)
        val b = if (Build.VERSION.SDK_INT >= 26) Notification.Builder(ctx, Shared.CH_FIND) else
            @Suppress("DEPRECATION") Notification.Builder(ctx)
        @Suppress("DEPRECATION")
        b.setContentTitle(title)
            .setContentText("Find my device: ${what.joinToString(", ")}. Tap Stop if this isn’t you.")
            .setSmallIcon(R.drawable.ic_stat_ecosystem)
            .setContentIntent(open)
            .setOngoing(true)
            .setVisibility(Notification.VISIBILITY_PUBLIC)
            .setCategory(Notification.CATEGORY_STATUS)
            .addAction(Notification.Action.Builder(null, "Stop", stop).build())
        if (Build.VERSION.SDK_INT < 26) @Suppress("DEPRECATION") b.setPriority(Notification.PRIORITY_HIGH)
        try {
            nm.notify(NOTE_ID, b.build())
        } catch (_: Exception) {
        }
    }

    // ========================================================== access log ==

    @Synchronized
    private fun record(ctx: Context, peer: String, what: String) {
        val list = try {
            JSONArray(prefs(ctx).getString("log", "[]"))
        } catch (_: Exception) {
            JSONArray()
        }
        list.put(JSONObject().put("t", System.currentTimeMillis()).put("peer", peer).put("what", what))
        val keep = JSONArray()
        for (i in maxOf(0, list.length() - LOG_MAX) until list.length()) keep.put(list.get(i))
        prefs(ctx).edit().putString("log", keep.toString()).apply()
    }

    /** The access log, oldest first: [{t, peer, what}]. */
    fun log(ctx: Context): String = prefs(ctx).getString("log", "[]") ?: "[]"

    fun clearLog(ctx: Context) {
        prefs(ctx).edit().remove("log").apply()
    }

    // ============================================================ channels ==

    private fun line(out: OutputStream, s: String) {
        synchronized(out) {
            out.write("$s\n".toByteArray())
            out.flush()
        }
    }

    private fun refuse(sock: Socket, out: OutputStream, code: String) {
        try {
            line(out, "ERR $code")
        } catch (_: Exception) {
        }
        try {
            sock.close()
        } catch (_: Exception) {
        }
    }

    /** Keeps the CPU running for a session while the phone sleeps (bounded). */
    private fun cpu(ctx: Context): PowerManager.WakeLock? = try {
        ctx.getSystemService(PowerManager::class.java)
            .newWakeLock(PowerManager.PARTIAL_WAKE_LOCK, "ecosystem:find")
            .apply { setReferenceCounted(false); acquire(30 * 60 * 1000L) }
    } catch (_: Exception) {
        null
    }

    /** Battery, screen, lock and network: how the phone is doing. */
    private fun status(ctx: Context): JSONObject {
        val bm = ctx.getSystemService(BatteryManager::class.java)
        val pm = ctx.getSystemService(PowerManager::class.java)
        val km = ctx.getSystemService(KeyguardManager::class.java)
        val net = try {
            val cm = ctx.getSystemService(ConnectivityManager::class.java)
            val caps = cm.getNetworkCapabilities(cm.activeNetwork)
            when {
                caps == null -> "none"
                caps.hasTransport(NetworkCapabilities.TRANSPORT_WIFI) -> "wifi"
                caps.hasTransport(NetworkCapabilities.TRANSPORT_CELLULAR) -> "mobile"
                caps.hasTransport(NetworkCapabilities.TRANSPORT_ETHERNET) -> "ethernet"
                else -> "other"
            }
        } catch (_: Exception) {
            "unknown"
        }
        return JSONObject()
            .put("battery", try { bm.getIntProperty(BatteryManager.BATTERY_PROPERTY_CAPACITY) } catch (_: Exception) { -1 })
            .put("charging", try { bm.isCharging } catch (_: Exception) { false })
            .put("screen_on", pm.isInteractive)
            .put("locked", km.isKeyguardLocked)
            .put("network", net)
    }

    private fun locJson(l: Location) = JSONObject()
        .put("lat", l.latitude).put("lng", l.longitude)
        .put("acc", if (l.hasAccuracy()) l.accuracy.toDouble() else -1.0)
        .put("alt", if (l.hasAltitude()) l.altitude else JSONObject.NULL)
        .put("speed", if (l.hasSpeed()) l.speed.toDouble() else JSONObject.NULL)
        .put("bearing", if (l.hasBearing()) l.bearing.toDouble() else JSONObject.NULL)
        .put("time", l.time)
        .put("provider", l.provider ?: "")

    /** The `find` channel: location and how the phone is doing. */
    @SuppressLint("MissingPermission")
    fun serve(ctx: Context, sock: Socket, input: InputStream, out: OutputStream, hello: JSONObject) {
        if (!allowed(ctx, hello)) return refuse(sock, out, "find_disabled")
        val peer = hello.optString("peer", "A paired device")
        line(out, "OK " + status(ctx).put("ch", "find").put("platform", "android").put("model", Build.MODEL)
            .put("can", can(ctx)))
        val id = begin(ctx, peer, "location", sock)
        val wake = cpu(ctx)
        val looper = HandlerThread("find").apply { start() }
        val handler = Handler(looper.looper)
        val lm = ctx.getSystemService(LocationManager::class.java)
        var listening = false
        var freshAt = 0L // uptime of the last live (not cached) fix
        var askedAt = 0L // ... and of the last request for one
        fun send(s: String) = try {
            line(out, s)
        } catch (_: Exception) {
            try { sock.close() } catch (_: Exception) {}
        }
        fun fix(l: Location) {
            freshAt = android.os.SystemClock.uptimeMillis()
            send("LOC:" + locJson(l))
        }
        val listener = object : LocationListener {
            override fun onLocationChanged(l: Location) = fix(l)
            override fun onProviderEnabled(provider: String) = send("INFO:" + JSONObject().put("can", can(ctx)))
            override fun onProviderDisabled(provider: String) = send("INFO:" + JSONObject().put("can", can(ctx)))
            @Deprecated("Deprecated in Java")
            override fun onStatusChanged(provider: String?, status: Int, extras: Bundle?) {}
        }
        fun providers(): List<String>? {
            val fine = granted(ctx, Manifest.permission.ACCESS_FINE_LOCATION)
            if (!fine && !granted(ctx, Manifest.permission.ACCESS_COARSE_LOCATION)) {
                send("INFO:" + JSONObject().put("error", "no_permission").put("can", can(ctx)))
                return null
            }
            // Android hands a background service fixes only while its foreground type includes
            // location: add it now if it can be added (it can't after a restart without
            // "Allow all the time").
            NodeService.instance?.let { s ->
                if (Build.VERSION.SDK_INT >= 29 && s.types and android.content.pm.ServiceInfo.FOREGROUND_SERVICE_TYPE_LOCATION == 0) {
                    try { s.refreshTypes() } catch (_: Exception) {}
                }
            }
            return buildList {
                if (fine) add(LocationManager.GPS_PROVIDER)
                add(LocationManager.NETWORK_PROVIDER)
                if (Build.VERSION.SDK_INT >= 31) add(LocationManager.FUSED_PROVIDER)
            }.filter { p -> try { lm.allProviders.contains(p) } catch (_: Exception) { false } }
        }
        /** Why no live fix came: Android's background limit, location off, or no signal. */
        fun noFix() {
            val s = NodeService.instance
            val typed = Build.VERSION.SDK_INT < 29 || s == null ||
                s.types and android.content.pm.ServiceInfo.FOREGROUND_SERVICE_TYPE_LOCATION != 0
            val reason = when {
                !can(ctx).optBoolean("location_on") -> "location_off"
                !typed && !can(ctx).optBoolean("background") -> "background"
                else -> "no_signal"
            }
            send("INFO:" + JSONObject().put("error", "no_fix").put("why", reason).put("can", can(ctx)))
        }
        /** One fresh fix now (a refresh), also while not listening. */
        fun fresh() {
            val list = providers() ?: return
            askedAt = android.os.SystemClock.uptimeMillis()
            for (p in list) {
                try {
                    if (Build.VERSION.SDK_INT >= 30) {
                        lm.getCurrentLocation(p, null, { r -> handler.post(r) }) { l -> if (l != null) fix(l) }
                    } else {
                        @Suppress("DEPRECATION")
                        lm.requestSingleUpdate(p, listener, looper.looper)
                    }
                } catch (_: Exception) {
                }
            }
            if (list.isEmpty()) send("INFO:" + JSONObject().put("error", "location_off").put("can", can(ctx)))
            val asked = askedAt
            handler.postDelayed({ if (freshAt < asked && askedAt == asked) noFix() }, 20_000)
        }
        fun start() {
            if (listening) return fresh()
            val list = providers() ?: return
            // the last known fix first: an answer right away, refined by live ones
            list.mapNotNull { p -> try { lm.getLastKnownLocation(p) } catch (_: Exception) { null } }
                .maxByOrNull { it.time }?.let { send("LOC:" + locJson(it).put("cached", true)) }
            for (p in list) {
                try {
                    lm.requestLocationUpdates(p, 2000L, 0f, listener, looper.looper)
                    listening = true
                } catch (e: Exception) {
                    send("INFO:" + JSONObject().put("error", "location_failed").put("detail", e.message ?: ""))
                }
            }
            if (!listening) {
                send("INFO:" + JSONObject().put("error", "location_off").put("can", can(ctx)))
                return
            }
            fresh() // a current fix as well: the updates may take a while to start
        }
        fun stop() {
            if (!listening) return
            listening = false
            try { lm.removeUpdates(listener) } catch (_: Exception) {}
        }
        val tick = object : Runnable {
            override fun run() {
                // with what it can do: the viewer notices location turned on or allowed there
                send("STATUS:" + status(ctx).put("can", can(ctx)))
                handler.postDelayed(this, 10_000)
            }
        }
        handler.postDelayed(tick, 10_000)
        try {
            while (true) {
                val l = VideoStream.readLine(input).trim()
                when (l.substringBefore(':').uppercase()) {
                    "LOCATE" -> handler.post { start() }
                    "REFRESH" -> handler.post { fresh() }
                    "STOP" -> handler.post { stop() }
                    "RING" -> ScreenHost.ring(l.substringAfter(':', "on").trim() != "off")
                    "LOCATION_ON" -> handler.post { send("INFO:" + JSONObject().put("location_on", locationOn(ctx)).put("can", can(ctx))) }
                    "PING" -> send("PONG:" + l.substringAfter(':', ""))
                }
            }
        } catch (_: Exception) {
        } finally {
            handler.removeCallbacksAndMessages(null)
            handler.post { stop() }
            looper.quitSafely()
            try { wake?.release() } catch (_: Exception) {}
            end(ctx, id)
            try { sock.close() } catch (_: Exception) {}
        }
    }

    /** Location services off: only direct access (the shell user) may switch them on. */
    private fun locationOn(ctx: Context): Boolean {
        val link = ShellLink.open(ctx, "control", JSONObject()) ?: return false
        return try {
            val o = link.first.getOutputStream()
            o.write("ACTION:location_on\n".toByteArray())
            o.flush()
            Thread.sleep(1500)
            can(ctx).optBoolean("location_on")
        } catch (_: Exception) {
            false
        } finally {
            try { link.first.close() } catch (_: Exception) {}
        }
    }

    // One camera preview at a time. Switching back <-> front, the viewer opens the new
    // channel while this side may still be closing the old one, and most phones can't have
    // two cameras open: the new one used to fail as "in use by another app".
    private val cameraLock = Any()
    private var cameraNow: Pair<Socket, CameraSource>? = null

    /** The camera preview (video channel, `source: camera`). */
    fun camera(ctx: Context, sock: Socket, input: InputStream, out: OutputStream, hello: JSONObject) {
        if (!allowed(ctx, hello)) return refuse(sock, out, "find_disabled")
        if (!granted(ctx, Manifest.permission.CAMERA)) return refuse(sock, out, "find_no_camera")
        synchronized(cameraLock) { cameraNow.also { cameraNow = null } }?.let { (oldSock, oldCam) ->
            try { oldSock.close() } catch (_: Exception) {}
            oldCam.close() // returns once Android released it
        }
        val src = try {
            CameraSource(ctx, hello.optString("facing", "back"))
        } catch (_: Exception) {
            return refuse(sock, out, "camera_unavailable")
        }
        synchronized(cameraLock) { cameraNow = sock to src }
        val (w, h, _) = src.displaySize()
        line(out, "OK " + JSONObject().put("ch", "video").put("codec", "h264").put("source", "camera")
            .put("facing", src.facing).put("rotation", src.rotation).put("upright", src.upright)
            .put("screen_w", w).put("screen_h", h)
            .put("cameras", JSONArray(src.facings)).put("platform", "android").put("model", Build.MODEL))
        val id = begin(ctx, hello.optString("peer", "A paired device"), "camera", sock)
        val wake = cpu(ctx)
        try {
            VideoStream(sock, input, out, hello, src).run()
        } finally {
            src.close()
            synchronized(cameraLock) { if (cameraNow?.second === src) cameraNow = null }
            try { wake?.release() } catch (_: Exception) {}
            end(ctx, id)
        }
    }

    /** The microphone (audio channel, `source: mic`). */
    fun microphone(ctx: Context, sock: Socket, input: InputStream, out: OutputStream, hello: JSONObject) {
        if (!allowed(ctx, hello)) return refuse(sock, out, "find_disabled")
        if (!granted(ctx, Manifest.permission.RECORD_AUDIO)) return refuse(sock, out, "find_no_mic")
        if (!AudioStream.supported()) return refuse(sock, out, "audio_unsupported")
        val rec = try {
            ScreenHost.micRecorder()
        } catch (_: Exception) {
            return refuse(sock, out, "mic_unavailable")
        }
        line(out, "OK " + JSONObject().put("ch", "audio").put("codec", "opus").put("source", "mic"))
        val id = begin(ctx, hello.optString("peer", "A paired device"), "microphone", sock)
        val wake = cpu(ctx)
        try {
            AudioStream(out, input, rec, "mic", hello).run()
        } finally {
            try { wake?.release() } catch (_: Exception) {}
            end(ctx, id)
        }
    }
}
