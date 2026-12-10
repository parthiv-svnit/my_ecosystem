// This file runs as the `shell` user through app_process (never inside the app
// process), where the hidden-API restrictions for apps do not apply.
@file:SuppressLint("BlockedPrivateApi", "DiscouragedPrivateApi", "PrivateApi", "SoonBlockedPrivateApi")

package com.example.my_ecosystem

import android.annotation.SuppressLint
import android.graphics.Rect
import android.hardware.display.VirtualDisplay
import android.os.Build
import android.os.IBinder
import android.os.Looper
import android.os.SystemClock
import android.view.InputDevice
import android.view.InputEvent
import android.view.KeyCharacterMap
import android.view.KeyEvent
import android.view.MotionEvent
import android.view.Surface
import org.json.JSONObject
import java.io.BufferedInputStream
import java.io.BufferedOutputStream
import java.io.File
import java.io.OutputStream
import java.net.InetAddress
import java.net.InetSocketAddress
import java.net.ServerSocket
import java.net.Socket
import java.security.MessageDigest
import java.text.SimpleDateFormat
import java.util.Date
import java.util.Locale
import kotlin.concurrent.thread
import kotlin.system.exitProcess

/**
 * Ecosystem's "direct access" helper.
 *
 * A paired PC starts it once per phone boot over USB (the app itself starts it
 * again later through the phone's own adb, see [ShellLink.revive]):
 *
 *     trap '' HUP; CLASSPATH=<this apk> setsid app_process /system/bin \
 *         --nice-name=ecosystem_shell com.example.my_ecosystem.ShellMain <token> <package> &
 *
 * The `trap` matters when adbd runs the command on a terminal: the shell exits at
 * once, and the hang-up that follows would end the new process before `setsid`
 * has taken it out of the terminal's session.
 *
 * It runs as Android's `shell` user (the same mechanism scrcpy and Shizuku
 * use), which may mirror the screen and inject input without asking: no
 * "Start now" prompt, real multi-touch and keys, and the phone's own screen
 * can stay off while it is used from another device.
 *
 * It only listens on 127.0.0.1 and every request must carry the app's secret
 * token, so only the Ecosystem app on this phone can use it (the app forwards
 * authenticated sessions of paired devices). When the app is updated it starts
 * the new version's helper in its place, so direct access lasts until the
 * phone restarts; it exits when the app is uninstalled, and restores the
 * screen on exit. It can also capture the phone's sound ([ShellAudio]).
 */
object ShellMain {
    const val PORT = 47809

    private lateinit var token: String
    private var apk = ""
    private var pkg = "com.example.my_ecosystem"

    /** null = not known yet; false = this Android won't mirror for the helper (the app captures instead). */
    @Volatile var captureWorks: Boolean? = null

    fun sh(cmd: String): String = try {
        val p = Runtime.getRuntime().exec(arrayOf("sh", "-c", cmd))
        val out = p.inputStream.bufferedReader().readText()
        p.waitFor()
        out
    } catch (e: Exception) {
        ""
    }
    private val started = System.currentTimeMillis()
    private val stamp = SimpleDateFormat("HH:mm:ss.SSS", Locale.US)

    fun log(m: String) {
        System.err.println("${stamp.format(Date())} $m")
    }

    @JvmStatic
    fun main(args: Array<String>) {
        if (args.firstOrNull() == "--probe") {
            probe()
            return
        }
        token = args.getOrNull(0)?.trim().orEmpty()
        if (token.length < 16) {
            log("usage: ShellMain <token> [package]")
            exitProcess(2)
        }
        pkg = args.getOrNull(1)?.trim()?.ifEmpty { null } ?: "com.example.my_ecosystem"
        apk = System.getenv("CLASSPATH") ?: System.getProperty("java.class.path") ?: ""
        try {
            Looper.prepareMainLooper()
        } catch (_: Exception) {
        }
        // app_process kills the whole process on any uncaught exception: one failing session
        // (a capture method this Android lacks, a codec error) would end direct access until
        // the next restart. Log it and lose just that thread.
        Thread.setDefaultUncaughtExceptionHandler { t, e -> log("thread ${t.name} failed: $e") }
        Workarounds.apply()

        // Replace an older helper (other app version / token), keep an identical one.
        val old = ping()
        if (old != null) {
            if (old.optString("apk") == apk && old.optString("tk") == hash(token)) {
                log("already running (pid ${old.optInt("pid")})")
                exitProcess(0)
            }
            val pid = old.optInt("pid", 0)
            if (pid > 0) {
                log("replacing helper pid $pid")
                android.os.Process.killProcess(pid)
            }
        }
        var server: ServerSocket? = null
        for (i in 0 until 30) {
            try {
                server = ServerSocket().apply {
                    reuseAddress = true
                    bind(InetSocketAddress(InetAddress.getByName("127.0.0.1"), PORT), 16)
                }
                break
            } catch (e: Exception) {
                Thread.sleep(100)
            }
        }
        if (server == null) {
            log("port $PORT busy")
            exitProcess(1)
        }
        Input.selfTest()
        // Fallback capture for Androids where the helper can't mirror itself: let the app's own
        // screen capture start without the "Start now" dialog (kept across reboots).
        sh("appops set $pkg PROJECT_MEDIA allow; appops set $pkg SYSTEM_ALERT_WINDOW allow")
        log("ready: sdk ${Build.VERSION.SDK_INT}, inject=${Input.allowed}, apk=$apk")
        thread(name = "capture-test", isDaemon = true) { CaptureTest.run() }

        thread(name = "watch", isDaemon = true) {
            while (true) {
                Thread.sleep(3000)
                if (apk.isNotEmpty() && !File(apk).exists()) {
                    // The app was updated (new APK path) or removed: this code is gone. After an
                    // update, start the new version's helper, so direct access survives updates
                    // without plugging the phone in again.
                    Sessions.restore()
                    val next = newApk()
                    if (next != null) {
                        log("app updated: restarting from $next")
                        relaunch(next)
                    } else {
                        log("app removed, exiting")
                    }
                    exitProcess(0)
                }
                Sessions.tick()
            }
        }
        thread(name = "accept", isDaemon = true) {
            while (true) {
                val s = try {
                    server.accept()
                } catch (e: Exception) {
                    log("accept failed: ${e.message}")
                    Thread.sleep(200)
                    continue
                }
                thread(isDaemon = true) { handle(s) }
            }
        }
        while (true) {
            try {
                Looper.loop()
                break // the looper was told to quit
            } catch (e: Throwable) {
                log("main loop: $e") // keep serving: a failed callback mustn't end the helper
            }
        }
    }

    /** Lists the hidden display / input APIs this Android build has (diagnostics). */
    private fun probe() {
        fun dump(cls: String, filter: (String) -> Boolean) {
            try {
                val c = Class.forName(cls)
                for (m in c.declaredMethods) {
                    if (filter(m.name)) log("$cls.${m.name}(${m.parameterTypes.joinToString { it.simpleName }}) static=${java.lang.reflect.Modifier.isStatic(m.modifiers)}")
                }
            } catch (e: Throwable) {
                log("$cls: $e")
            }
        }
        dump("android.hardware.display.DisplayManager") { it.contains("VirtualDisplay") }
        dump("android.hardware.display.IDisplayManager\$Stub\$Proxy") { it.contains("VirtualDisplay") }
        dump("android.hardware.display.VirtualDisplayConfig\$Builder") { true }
        dump("android.view.SurfaceControl") { it.contains("Display") || it.contains("Transaction") }
        dump("android.hardware.display.DisplayManagerGlobal\$VirtualDisplayCallback") { true }
        dump("android.view.SurfaceControl\$Transaction") { it.contains("Display") || it.contains("LayerStack") || it.contains("reparent") }
        dump("android.view.SurfaceControl") { it.lowercase().contains("mirror") }
        dump("android.window.ScreenCapture") { true }
        try {
            val dc = Power.displayControlClass()
            for (m in dc.declaredMethods) log("DisplayControl.${m.name}(${m.parameterTypes.joinToString { it.simpleName }})")
        } catch (e: Throwable) {
            log("DisplayControl: $e")
        }
        try {
            for (c in Class.forName("android.hardware.display.DisplayManagerGlobal\$VirtualDisplayCallback").declaredConstructors) {
                log("VirtualDisplayCallback(${c.parameterTypes.joinToString { it.simpleName }})")
            }
        } catch (e: Throwable) {
            log("ctor: $e")
        }
    }

    /**
     * The installed APK after an update (`pm path` lists base.apk and any splits);
     * null when the app is gone. The package manager may need a moment, so it's
     * asked a few times.
     */
    private fun newApk(): String? {
        for (i in 0 until 20) {
            val paths = sh("pm path $pkg").lines().map { it.trim().removePrefix("package:") }
                .filter { it.endsWith(".apk") }
            val base = paths.firstOrNull { it.endsWith("/base.apk") } ?: paths.firstOrNull()
            if (base != null && base != apk && File(base).exists()) return base
            Thread.sleep(500)
        }
        return null
    }

    /** Starts the helper from [path] exactly the way the PC does over adb; it replaces this one. */
    private fun relaunch(path: String) {
        val q = { s: String -> "'" + s.replace("'", "'\\''") + "'" }
        sh("trap '' HUP; CLASSPATH=${q(path)} setsid app_process /system/bin --nice-name=ecosystem_shell " +
            "com.example.my_ecosystem.ShellMain ${q(token)} ${q(pkg)} " +
            "> /data/local/tmp/ecosystem_shell.log 2>&1 < /dev/null &")
        Thread.sleep(300)
    }

    private fun hash(t: String): String =
        MessageDigest.getInstance("SHA-256").digest(t.toByteArray()).joinToString("") { "%02x".format(it) }.take(16)

    /** The helper already listening on [PORT], if any. */
    private fun ping(): JSONObject? = try {
        Socket().use { s ->
            s.connect(InetSocketAddress("127.0.0.1", PORT), 500)
            s.soTimeout = 1500
            s.getOutputStream().write("HELLO {\"ch\":\"ping\"}\n".toByteArray())
            val line = VideoStream.readLine(BufferedInputStream(s.getInputStream()))
            if (line.startsWith("OK ")) JSONObject(line.substring(3)) else null
        }
    } catch (_: Exception) {
        null
    }

    private fun info(ch: String): JSONObject {
        val d = DisplayReader.get()
        return JSONObject().put("platform", "android").put("ch", ch).put("screen_w", d.w).put("screen_h", d.h)
            .put("h264", true).put("model", Build.MODEL).put("direct", true)
    }

    private fun handle(s: Socket) {
        try {
            s.tcpNoDelay = true
            s.soTimeout = 10_000
            val input = BufferedInputStream(s.getInputStream(), 1 shl 16)
            val out = BufferedOutputStream(s.getOutputStream(), 1 shl 16)
            val line = VideoStream.readLine(input)
            if (!line.startsWith("HELLO ")) throw IllegalArgumentException("bad hello")
            val hello = JSONObject(line.substring(6))
            val ch = hello.optString("ch")
            if (ch == "ping") {
                val j = JSONObject().put("pid", android.os.Process.myPid()).put("apk", apk).put("tk", hash(token))
                    .put("sdk", Build.VERSION.SDK_INT).put("inject", Input.allowed).put("panel", Power.supported)
                    .put("audio", ShellAudio.supported).put("uptime", (System.currentTimeMillis() - started) / 1000)
                captureWorks?.let { j.put("capture", it) }
                write(out, "OK $j")
                s.close()
                return
            }
            if (!MessageDigest.isEqual(hello.optString("token").toByteArray(), token.toByteArray())) {
                write(out, "ERR bad_token")
                s.close()
                return
            }
            s.soTimeout = 0
            when (ch) {
                "video" -> {
                    if (hello.optString("display") == "dex") return dexVideo(s, input, out, hello)
                    write(out, "OK ${info("video").put("codec", "h264")}")
                    Sessions.begin(hello.optBoolean("screen_off", false))
                    try {
                        VideoStream(s, input, out, hello, ShellCapture(), ::log).run()
                    } finally {
                        Sessions.end()
                    }
                }
                "control" -> {
                    val dex = hello.optString("display") == "dex"
                    val i = info("control").put("inject", Input.allowed)
                    if (dex) i.put("display", "dex").put("screen_w", DexDisplay.width).put("screen_h", DexDisplay.height)
                    write(out, "OK $i")
                    Control(out, dex).run(input)
                }
                "audio" -> {
                    // everything the phone plays; it goes quiet meanwhile and the viewer plays it
                    val rec = try {
                        ShellAudio.record()
                    } catch (e: Throwable) {
                        log("audio: $e")
                        write(out, "ERR audio_unavailable")
                        return
                    }
                    write(out, "OK " + JSONObject().put("ch", "audio").put("codec", "opus").put("source", "output")
                        .put("direct", true))
                    AudioStream(out, input, rec, "output", hello, ::log, ShellAudio::start).run()
                }
                "session" -> {
                    // The app captures the screen itself; we keep the phone awake / dark meanwhile.
                    write(out, "OK {}")
                    Sessions.begin(hello.optBoolean("screen_off", false))
                    try {
                        while (input.read() >= 0) {
                        }
                    } finally {
                        Sessions.end()
                    }
                }
                "quit" -> {
                    write(out, "OK {}")
                    Sessions.restore()
                    exitProcess(0)
                }
                else -> write(out, "ERR unsupported_channel")
            }
        } catch (e: Exception) {
            if (e !is java.io.IOException) log("session: $e")
        } finally {
            try {
                s.close()
            } catch (_: Exception) {
            }
        }
    }

    /**
     * The desktop display (DeX on Samsung One UI 8+) shown on a PC: made at the size the PC
     * asks for (its monitor), kept awake like any session ([Sessions]).
     */
    private fun dexVideo(s: Socket, input: java.io.InputStream, out: OutputStream, hello: JSONObject) {
        val (w, h, dpi) = DexDisplay.sizeFor(hello.optInt("dex_w", 1920), hello.optInt("dex_h", 1080), hello.optInt("dex_dpi", 0))
        val capture = DexCapture(w, h, dpi)
        write(out, "OK ${info("video").put("codec", "h264").put("display", "dex").put("screen_w", w).put("screen_h", h)
            .put("dpi", dpi)}")
        Sessions.begin(hello.optBoolean("screen_off", false))
        try {
            VideoStream(s, input, out, hello, capture, ::log).run()
        } finally {
            capture.close()
            Sessions.end()
        }
    }

    private fun write(out: OutputStream, line: String) {
        synchronized(out) {
            out.write("$line\n".toByteArray())
            out.flush()
        }
    }

    // ============================================================ sessions ==

    /** Wakes the phone for a viewer, keeps its panel dark if asked, and puts it back afterwards. */
    object Sessions {
        private var count = 0
        private var sleepAfter = false
        @Volatile var wantDark = false
        private var dark = false

        @Synchronized
        fun begin(screenOff: Boolean) {
            count++
            if (count == 1) {
                sleepAfter = !Power.interactive()
                if (sleepAfter) Input.tap(KeyEvent.KEYCODE_WAKEUP)
            }
            if (screenOff) wantDark = true
            // after waking, Android turns the panel on itself: apply a moment later too
            thread(isDaemon = true) {
                Thread.sleep(700)
                tick()
            }
        }

        @Synchronized
        fun end() {
            count--
            if (count <= 0) {
                count = 0
                restore()
            }
        }

        @Synchronized
        fun setDark(on: Boolean) {
            wantDark = on
            if (!on && dark) {
                Power.panel(true)
                dark = false
            }
            tick()
        }

        /** Re-applies "panel off" (Android turns it back on after rotation, power key, ...). */
        @Synchronized
        fun tick() {
            if (count > 0 && wantDark) {
                if (Power.panel(false)) dark = true
            }
        }

        @Synchronized
        fun restore() {
            if (dark) Power.panel(true)
            dark = false
            wantDark = false
            if (sleepAfter) {
                sleepAfter = false
                Input.tap(KeyEvent.KEYCODE_SLEEP)
            }
        }
    }

    // ============================================================= control ==

    /**
     * Same text protocol as the app's control channel; input is injected like real touches / keys.
     * [dex]: it goes to the desktop display ([DexDisplay]) instead, the mouse as a real mouse
     * (hover, buttons, right-click menus) - from a PC's DeX window (MOVETO, absolute) or a
     * trackpad (MOVE, relative: the PC draws that pointer from the POS lines it gets).
     */
    class Control(private val out: OutputStream, private val dex: Boolean = false) {
        private class Pointer(val id: Int, var x: Float, var y: Float)

        private val pointers = ArrayList<Pointer>()
        private var downTime = 0L
        private var size = DisplayReader.get()
        private var sizeAt = 0L
        private val held = HashSet<Int>()
        private var meta = 0
        private var mouse = false // this session uses the virtual mouse (trackpad mode)
        private var mouseFailed = false

        /** The virtual mouse, made on first use; false (said once) where UHID isn't there. */
        private fun mouse(): Boolean {
            if (mouse) return true
            if (mouseFailed) return false
            mouse = UhidMouse.acquire()
            if (!mouse) {
                mouseFailed = true
                reply("ERR mouse_unavailable")
            }
            return mouse
        }

        // dex: the desktop's mouse (buttons held, since when), and where others' moves are told
        private var buttons = 0
        private var mouseDown = 0L
        private var pressed = false // between the mouse's DOWN and UP (one gesture, one down time)
        private val cursorWatch: (Control, Float, Float) -> Unit = { from, x, y -> if (from !== this) tellCursor(x, y) }
        private var toldAt = 0L

        fun run(input: java.io.InputStream) {
            if (dex) DexDisplay.watchers.add(cursorWatch)
            try {
                while (true) {
                    val line = VideoStream.readLine(input)
                    if (line.isNotEmpty()) {
                        try {
                            if (dex) {
                                // no desktop display (yet / anymore): nothing to send input to
                                if (DexDisplay.id < 0) continue
                                Input.target.set(DexDisplay.id)
                            }
                            handle(line)
                        } catch (e: Exception) {
                            if (e is SecurityException) reply("ERR inject_denied")
                        }
                    }
                }
            } catch (_: Exception) {
            } finally {
                if (dex) DexDisplay.watchers.remove(cursorWatch)
                releaseAll()
                if (mouse) {
                    mouse = false
                    UhidMouse.release()
                }
                Input.target.remove()
            }
        }

        /** A trackpad moved the desktop's pointer: where to draw it (paced to ~60 per second). */
        private fun tellCursor(x: Float, y: Float) {
            val now = SystemClock.uptimeMillis()
            if (now - toldAt < 15) return
            toldAt = now
            val w = DexDisplay.width.coerceAtLeast(1)
            val h = DexDisplay.height.coerceAtLeast(1)
            try {
                reply("POS:${"%.4f".format(java.util.Locale.ROOT, x / w)},${"%.4f".format(java.util.Locale.ROOT, y / h)}")
            } catch (_: Exception) {
            }
        }

        /** The desktop's mouse at (x, y): hovering, or dragging with buttons held. */
        private fun mouseAt(x: Float, y: Float) {
            mouseEvent(if (buttons != 0) MotionEvent.ACTION_MOVE else MotionEvent.ACTION_HOVER_MOVE, x, y)
        }

        private fun mouseButton(name: String, down: Boolean) {
            // a mouse's side buttons are keys on Android (a real mouse's become BACK / FORWARD)
            when (name) {
                "x1", "back" -> return Input.key(if (down) KeyEvent.ACTION_DOWN else KeyEvent.ACTION_UP, KeyEvent.KEYCODE_BACK, 0)
                "x2", "forward" -> return Input.key(if (down) KeyEvent.ACTION_DOWN else KeyEvent.ACTION_UP, KeyEvent.KEYCODE_FORWARD, 0)
            }
            val b = when (name) {
                "right" -> MotionEvent.BUTTON_SECONDARY
                "middle" -> MotionEvent.BUTTON_TERTIARY
                else -> MotionEvent.BUTTON_PRIMARY
            }
            val x = DexDisplay.cursorX
            val y = DexDisplay.cursorY
            if (down) {
                if (buttons and b != 0) return
                val first = buttons == 0
                buttons = buttons or b
                if (first) {
                    mouseDown = SystemClock.uptimeMillis()
                    pressed = true
                    mouseEvent(MotionEvent.ACTION_DOWN, x, y)
                }
                mouseEvent(MotionEvent.ACTION_BUTTON_PRESS, x, y, b)
            } else {
                if (buttons and b == 0) return
                buttons = buttons and b.inv()
                mouseEvent(MotionEvent.ACTION_BUTTON_RELEASE, x, y, b)
                if (buttons == 0) {
                    mouseEvent(MotionEvent.ACTION_UP, x, y)
                    pressed = false
                }
            }
        }

        /** One event of the desktop's mouse; all of a press (DOWN ... UP) share its down time, like a real mouse's. */
        private fun mouseEvent(action: Int, x: Float, y: Float, actionButton: Int = 0) {
            val now = SystemClock.uptimeMillis()
            val props = arrayOf(MotionEvent.PointerProperties().apply { id = 0; toolType = MotionEvent.TOOL_TYPE_MOUSE })
            val coords = arrayOf(MotionEvent.PointerCoords().apply {
                this.x = x
                this.y = y
                pressure = if (buttons != 0 || action == MotionEvent.ACTION_UP) 1f else 0f
            })
            val e = MotionEvent.obtain(if (pressed) mouseDown else now, now,
                action, 1, props, coords, 0, buttons, 1f, 1f, 0, 0, InputDevice.SOURCE_MOUSE, 0)
            if (actionButton != 0) Input.setActionButton(e, actionButton)
            Input.inject(e)
            e.recycle()
        }

        private fun reply(s: String) = write(out, s)

        private fun px(nx: String, ny: String): Pair<Float, Float> {
            if (dex) {
                return Pair(nx.toFloat().coerceIn(0f, 1f) * (DexDisplay.width - 1).coerceAtLeast(0),
                    ny.toFloat().coerceIn(0f, 1f) * (DexDisplay.height - 1).coerceAtLeast(0))
            }
            val now = SystemClock.uptimeMillis()
            if (now - sizeAt > 500) {
                size = DisplayReader.get()
                sizeAt = now
            }
            val x = nx.toFloat().coerceIn(0f, 1f) * (size.w - 1)
            val y = ny.toFloat().coerceIn(0f, 1f) * (size.h - 1)
            return Pair(x, y)
        }

        fun handle(line: String) {
            val cmd = line.substringBefore(':').uppercase()
            val v = line.substringAfter(':', "")
            when (cmd) {
                "PING" -> reply("PONG:$v")
                "TOUCH" -> {
                    val p = v.split(',')
                    if (p.size >= 4) {
                        val (x, y) = px(p[2], p[3])
                        touch(p[0], (p[1].toIntOrNull() ?: 0) and 31, x, y)
                    }
                }
                "SCROLL", "HSCROLL" -> {
                    val p = v.split(',')
                    val n = p[0].toFloatOrNull() ?: 0f
                    if (p.size < 3 && dex) {
                        // a trackpad on the desktop: where its pointer is
                        scroll(DexDisplay.cursorX, DexDisplay.cursorY, if (cmd == "SCROLL") n else 0f, if (cmd == "HSCROLL") n else 0f)
                    } else if (p.size < 3 && mouse) {
                        // trackpad: the wheel turns where the pointer is
                        UhidMouse.wheel(if (cmd == "SCROLL") n else 0f, if (cmd == "HSCROLL") n else 0f)
                    } else {
                        val (x, y) = if (p.size >= 3) px(p[1], p[2]) else Pair(size.w / 2f, size.h / 2f)
                        scroll(x, y, if (cmd == "SCROLL") n else 0f, if (cmd == "HSCROLL") n else 0f)
                    }
                }
                // Trackpad mode (no picture on the other side): a mouse pointer, moved by (dx, dy).
                "MOVE" -> {
                    val p = v.split(',')
                    if (p.size < 2) return
                    val dx = p[0].toFloatOrNull() ?: 0f
                    val dy = p[1].toFloatOrNull() ?: 0f
                    if (dex) {
                        val (x, y) = DexDisplay.moveCursor(dx, dy)
                        mouseAt(x, y)
                        for (w in DexDisplay.watchers) w(this, x, y)
                    } else if (mouse()) {
                        UhidMouse.move(dx, dy)
                    }
                }
                // the desktop's window on a PC: the mouse where the PC's is
                "MOVETO" -> if (dex) {
                    val p = v.split(',')
                    if (p.size >= 2) {
                        val (x, y) = px(p[0], p[1])
                        DexDisplay.cursorX = x
                        DexDisplay.cursorY = y
                        mouseAt(x, y)
                    }
                }
                "DOWN", "UP" -> {
                    val b = v.trim().lowercase().ifEmpty { "left" }
                    if (dex) mouseButton(b, cmd == "DOWN") else if (mouse()) UhidMouse.button(b, cmd == "DOWN")
                }
                "CLICK" -> {
                    val b = v.trim().lowercase().ifEmpty { "left" }
                    if (dex) {
                        mouseButton(b, true)
                        mouseButton(b, false)
                    } else if (mouse()) {
                        UhidMouse.click(b)
                    }
                }
                "TYPE" -> Input.text(v)
                "KEY" -> combo(v.trim().lowercase())
                "KEYDOWN", "KEYUP" -> key(v.trim().lowercase(), cmd == "KEYDOWN")
                "ACTION" -> action(v.trim().lowercase())
                "SCREEN" -> Sessions.setDark(v.trim().lowercase() == "off")
                "RELEASE" -> releaseAll()
            }
        }

        private fun touch(kind: String, id: Int, x: Float, y: Float) {
            val now = SystemClock.uptimeMillis()
            when (kind) {
                "down" -> {
                    val existing = pointers.find { it.id == id }
                    if (existing != null) {
                        existing.x = x; existing.y = y
                        motion(MotionEvent.ACTION_MOVE, now)
                        return
                    }
                    if (pointers.isEmpty()) downTime = now
                    pointers.add(Pointer(id, x, y))
                    val i = pointers.size - 1
                    motion(
                        if (pointers.size == 1) MotionEvent.ACTION_DOWN
                        else MotionEvent.ACTION_POINTER_DOWN or (i shl MotionEvent.ACTION_POINTER_INDEX_SHIFT),
                        now,
                    )
                }
                "move" -> {
                    val p = pointers.find { it.id == id } ?: return
                    p.x = x; p.y = y
                    motion(MotionEvent.ACTION_MOVE, now)
                }
                "up", "cancel" -> {
                    val i = pointers.indexOfFirst { it.id == id }
                    if (i < 0) return
                    pointers[i].x = x; pointers[i].y = y
                    val action = when {
                        kind == "cancel" -> MotionEvent.ACTION_CANCEL
                        pointers.size == 1 -> MotionEvent.ACTION_UP
                        else -> MotionEvent.ACTION_POINTER_UP or (i shl MotionEvent.ACTION_POINTER_INDEX_SHIFT)
                    }
                    motion(action, now)
                    if (kind == "cancel") pointers.clear() else pointers.removeAt(i)
                }
            }
        }

        private fun motion(action: Int, now: Long) {
            val n = pointers.size
            if (n == 0) return
            val props = Array(n) { i ->
                MotionEvent.PointerProperties().apply {
                    id = pointers[i].id
                    toolType = MotionEvent.TOOL_TYPE_FINGER
                }
            }
            val coords = Array(n) { i ->
                MotionEvent.PointerCoords().apply {
                    x = pointers[i].x
                    y = pointers[i].y
                    pressure = 1f
                    size = 1f
                }
            }
            val e = MotionEvent.obtain(downTime, now, action, n, props, coords, 0, 0, 1f, 1f, 0, 0,
                InputDevice.SOURCE_TOUCHSCREEN, 0)
            Input.inject(e)
            e.recycle()
        }

        private fun scroll(x: Float, y: Float, v: Float, h: Float) {
            val now = SystemClock.uptimeMillis()
            val props = arrayOf(MotionEvent.PointerProperties().apply { id = 0; toolType = MotionEvent.TOOL_TYPE_MOUSE })
            val coords = arrayOf(MotionEvent.PointerCoords().apply {
                this.x = x
                this.y = y
                setAxisValue(MotionEvent.AXIS_VSCROLL, v)
                setAxisValue(MotionEvent.AXIS_HSCROLL, h)
            })
            val e = MotionEvent.obtain(now, now, MotionEvent.ACTION_SCROLL, 1, props, coords, 0, 0, 1f, 1f, 0, 0,
                InputDevice.SOURCE_MOUSE, 0)
            Input.inject(e)
            e.recycle()
        }

        private fun key(name: String, down: Boolean) {
            val code = Keys.code(name) ?: return
            val m = Keys.meta(code)
            if (m != 0) meta = if (down) meta or m else meta and m.inv()
            if (down) held.add(code) else held.remove(code)
            Input.key(if (down) KeyEvent.ACTION_DOWN else KeyEvent.ACTION_UP, code, meta)
        }

        /** "ctrl+shift+t", "enter", "paste" ... */
        private fun combo(c: String) {
            val parts = c.split('+').filter { it.isNotEmpty() }
            if (parts.isEmpty()) return
            val mods = parts.dropLast(1).mapNotNull { Keys.code(it) }
            val code = Keys.code(parts.last()) ?: return
            var m = 0
            for (k in mods) {
                m = m or Keys.meta(k)
                Input.key(KeyEvent.ACTION_DOWN, k, m)
            }
            Input.key(KeyEvent.ACTION_DOWN, code, m)
            Input.key(KeyEvent.ACTION_UP, code, m)
            for (k in mods.reversed()) {
                m = m and Keys.meta(k).inv()
                Input.key(KeyEvent.ACTION_UP, k, m)
            }
        }

        private fun action(name: String) {
            when (name) {
                "back" -> Input.tap(KeyEvent.KEYCODE_BACK)
                "home" -> Input.tap(KeyEvent.KEYCODE_HOME)
                "recents" -> Input.tap(KeyEvent.KEYCODE_APP_SWITCH)
                "notifications" -> exec("cmd statusbar expand-notifications")
                "quicksettings" -> exec("cmd statusbar expand-settings")
                "collapse" -> exec("cmd statusbar collapse")
                "power" -> Input.tap(KeyEvent.KEYCODE_POWER)
                "lock" -> Input.tap(KeyEvent.KEYCODE_SLEEP)
                "wake" -> Input.tap(KeyEvent.KEYCODE_WAKEUP)
                "volup" -> Input.tap(KeyEvent.KEYCODE_VOLUME_UP)
                "voldown" -> Input.tap(KeyEvent.KEYCODE_VOLUME_DOWN)
                "mute" -> Input.tap(KeyEvent.KEYCODE_VOLUME_MUTE)
                "screenshot" -> Input.tap(KeyEvent.KEYCODE_SYSRQ)
                "playpause" -> Input.tap(KeyEvent.KEYCODE_MEDIA_PLAY_PAUSE)
                "next" -> Input.tap(KeyEvent.KEYCODE_MEDIA_NEXT)
                "prev" -> Input.tap(KeyEvent.KEYCODE_MEDIA_PREVIOUS)
                "screen_off" -> Sessions.setDark(true)
                "screen_on" -> Sessions.setDark(false)
                "rotate" -> exec("settings put system accelerometer_rotation 0; " +
                    "settings put system user_rotation ${(DisplayReader.get().rotation + 1) % 4}")
                // finding a lost phone whose location services are off (a controlling device could
                // switch them on by touch anyway)
                "location_on" -> exec("cmd location set-location-enabled true 2>/dev/null || " +
                    "settings put secure location_mode 3")
            }
        }

        private fun releaseAll() {
            if (pointers.isNotEmpty()) {
                motion(MotionEvent.ACTION_CANCEL, SystemClock.uptimeMillis())
                pointers.clear()
            }
            for (k in held.toList()) Input.key(KeyEvent.ACTION_UP, k, 0)
            held.clear()
            meta = 0
            if (mouse) UhidMouse.letGo()
            if (dex && pressed && DexDisplay.id >= 0) {
                buttons = 0
                mouseEvent(MotionEvent.ACTION_CANCEL, DexDisplay.cursorX, DexDisplay.cursorY)
                pressed = false
            }
        }

        private fun exec(cmd: String) {
            thread(isDaemon = true) {
                try {
                    Runtime.getRuntime().exec(arrayOf("sh", "-c", cmd)).waitFor()
                } catch (_: Exception) {
                }
            }
        }
    }
}

// ======================================================== capture test ==

/** Checks once whether the helper's own mirroring yields frames on this Android. */
object CaptureTest {
    fun run() {
        for (i in 0 until 60) {
            if (Power.interactive()) break // a dark screen yields no frames: wait until it is on
            Thread.sleep(2000)
        }
        if (!Power.interactive() || ShellMain.captureWorks != null) return
        val source = ShellCapture()
        var codec: android.media.MediaCodec? = null
        var surface: Surface? = null
        try {
            val c = android.media.MediaCodec.createEncoderByType("video/avc")
            codec = c
            val f = android.media.MediaFormat.createVideoFormat("video/avc", 320, 640).apply {
                setInteger(android.media.MediaFormat.KEY_COLOR_FORMAT,
                    android.media.MediaCodecInfo.CodecCapabilities.COLOR_FormatSurface)
                setInteger(android.media.MediaFormat.KEY_BIT_RATE, 1_000_000)
                setInteger(android.media.MediaFormat.KEY_FRAME_RATE, 30)
                setInteger(android.media.MediaFormat.KEY_I_FRAME_INTERVAL, 10)
            }
            c.configure(f, null, null, android.media.MediaCodec.CONFIGURE_FLAG_ENCODE)
            val s = c.createInputSurface()
            surface = s
            c.start()
            if (!source.attach(s, 320, 640, 160)) {
                ShellMain.captureWorks = false
                return
            }
            val info = android.media.MediaCodec.BufferInfo()
            var t0 = SystemClock.uptimeMillis()
            while (true) {
                val idx = c.dequeueOutputBuffer(info, 50_000)
                if (idx >= 0) {
                    val frame = info.flags and android.media.MediaCodec.BUFFER_FLAG_CODEC_CONFIG == 0
                    c.releaseOutputBuffer(idx, false)
                    if (frame) {
                        source.gotFrames()
                        ShellMain.captureWorks = true
                        break
                    }
                }
                if (SystemClock.uptimeMillis() - t0 > 1500) {
                    if (source.noFrames(s) != true) {
                        ShellMain.captureWorks = false
                        break
                    }
                    t0 = SystemClock.uptimeMillis()
                }
            }
        } catch (e: Exception) {
            ShellMain.log("capture test: $e")
        } finally {
            surface?.let { source.detach(it) }
            try { codec?.stop() } catch (_: Exception) {}
            try { codec?.release() } catch (_: Exception) {}
            surface?.release()
            ShellMain.log("capture test: works=${ShellMain.captureWorks}")
        }
    }
}

// ================================================================= input ==

/** Real input events through InputManager (no Accessibility, no gesture latency). */
object Input {
    private var manager: Any? = null
    private var injectMethod: java.lang.reflect.Method? = null
    @Volatile var allowed = false
        private set

    init {
        try {
            val cls = try {
                Class.forName("android.hardware.input.InputManagerGlobal") // Android 14+
            } catch (_: ClassNotFoundException) {
                android.hardware.input.InputManager::class.java
            }
            manager = cls.getDeclaredMethod("getInstance").invoke(null)
            injectMethod = manager!!.javaClass.getMethod("injectInputEvent", InputEvent::class.java, Int::class.javaPrimitiveType)
        } catch (e: Exception) {
            ShellMain.log("input unavailable: $e")
        }
    }

    /** Some phones (e.g. Xiaomi without "USB debugging (Security settings)") refuse injection. */
    fun selfTest() {
        val now = SystemClock.uptimeMillis()
        val e = MotionEvent.obtain(now, now, MotionEvent.ACTION_CANCEL, 0f, 0f, 0)
        e.source = InputDevice.SOURCE_TOUCHSCREEN
        allowed = try {
            injectMethod?.invoke(manager, e, 0)
            injectMethod != null
        } catch (t: java.lang.reflect.InvocationTargetException) {
            t.targetException !is SecurityException
        } catch (_: Exception) {
            false
        }
        e.recycle()
    }

    /** The display this thread's events go to: a desktop display's id, or 0 for the phone's screen. */
    val target: ThreadLocal<Int> = ThreadLocal.withInitial { 0 }

    private val setDisplayId: java.lang.reflect.Method? by lazy {
        try {
            InputEvent::class.java.getMethod("setDisplayId", Int::class.javaPrimitiveType)
        } catch (_: Exception) {
            null
        }
    }

    private val actionButton: java.lang.reflect.Method? by lazy {
        try {
            MotionEvent::class.java.getMethod("setActionButton", Int::class.javaPrimitiveType)
        } catch (_: Exception) {
            null
        }
    }

    /** Which button a BUTTON_PRESS / BUTTON_RELEASE is about (hidden API). */
    fun setActionButton(e: MotionEvent, button: Int) {
        try {
            actionButton?.invoke(e, button)
        } catch (_: Exception) {
        }
    }

    fun inject(e: InputEvent): Boolean {
        val m = injectMethod ?: return false
        val display = target.get() ?: 0
        if (display > 0) {
            try {
                setDisplayId?.invoke(e, display)
            } catch (_: Exception) {
            }
        }
        return try {
            m.invoke(manager, e, 0) as Boolean // async: lowest latency, order is kept
        } catch (t: java.lang.reflect.InvocationTargetException) {
            val cause = t.targetException
            if (cause is SecurityException) {
                allowed = false
                throw cause
            }
            false
        }
    }

    fun key(action: Int, code: Int, meta: Int) {
        val now = SystemClock.uptimeMillis()
        inject(KeyEvent(now, now, action, code, 0, meta, KeyCharacterMap.VIRTUAL_KEYBOARD, 0, 0, InputDevice.SOURCE_KEYBOARD))
    }

    fun tap(code: Int) {
        key(KeyEvent.ACTION_DOWN, code, 0)
        key(KeyEvent.ACTION_UP, code, 0)
    }

    private val charMap: KeyCharacterMap by lazy { KeyCharacterMap.load(KeyCharacterMap.VIRTUAL_KEYBOARD) }

    /** Types text with key events (characters the keyboard map lacks are skipped; the app pastes those). */
    fun text(t: String) {
        val all = charMap.getEvents(t.toCharArray())
        val events = all?.toList() ?: t.flatMap { c -> charMap.getEvents(charArrayOf(c))?.toList() ?: emptyList() }
        for (e in events) inject(KeyEvent.changeTimeRepeat(e, SystemClock.uptimeMillis(), 0))
    }
}

object Keys {
    private val named = mapOf(
        "enter" to KeyEvent.KEYCODE_ENTER, "numenter" to KeyEvent.KEYCODE_NUMPAD_ENTER,
        "backspace" to KeyEvent.KEYCODE_DEL, "delete" to KeyEvent.KEYCODE_FORWARD_DEL, "tab" to KeyEvent.KEYCODE_TAB,
        "esc" to KeyEvent.KEYCODE_ESCAPE, "space" to KeyEvent.KEYCODE_SPACE, "left" to KeyEvent.KEYCODE_DPAD_LEFT,
        "right" to KeyEvent.KEYCODE_DPAD_RIGHT, "up" to KeyEvent.KEYCODE_DPAD_UP, "down" to KeyEvent.KEYCODE_DPAD_DOWN,
        "home" to KeyEvent.KEYCODE_MOVE_HOME, "end" to KeyEvent.KEYCODE_MOVE_END, "pgup" to KeyEvent.KEYCODE_PAGE_UP,
        "pgdn" to KeyEvent.KEYCODE_PAGE_DOWN, "insert" to KeyEvent.KEYCODE_INSERT, "menu" to KeyEvent.KEYCODE_MENU,
        "paste" to KeyEvent.KEYCODE_PASTE, "copy" to KeyEvent.KEYCODE_COPY, "cut" to KeyEvent.KEYCODE_CUT,
        "ctrl" to KeyEvent.KEYCODE_CTRL_LEFT, "rctrl" to KeyEvent.KEYCODE_CTRL_RIGHT,
        "shift" to KeyEvent.KEYCODE_SHIFT_LEFT, "rshift" to KeyEvent.KEYCODE_SHIFT_RIGHT,
        "alt" to KeyEvent.KEYCODE_ALT_LEFT, "ralt" to KeyEvent.KEYCODE_ALT_RIGHT,
        "win" to KeyEvent.KEYCODE_META_LEFT, "rwin" to KeyEvent.KEYCODE_META_RIGHT,
        "capslock" to KeyEvent.KEYCODE_CAPS_LOCK, "numlock" to KeyEvent.KEYCODE_NUM_LOCK,
        "scrolllock" to KeyEvent.KEYCODE_SCROLL_LOCK, "printscreen" to KeyEvent.KEYCODE_SYSRQ,
        "pause" to KeyEvent.KEYCODE_BREAK, "volumeup" to KeyEvent.KEYCODE_VOLUME_UP,
        "volumedown" to KeyEvent.KEYCODE_VOLUME_DOWN, "volumemute" to KeyEvent.KEYCODE_VOLUME_MUTE,
        "mediaplaypause" to KeyEvent.KEYCODE_MEDIA_PLAY_PAUSE, "medianext" to KeyEvent.KEYCODE_MEDIA_NEXT,
        "mediaprev" to KeyEvent.KEYCODE_MEDIA_PREVIOUS, "mediastop" to KeyEvent.KEYCODE_MEDIA_STOP,
        "-" to KeyEvent.KEYCODE_MINUS, "=" to KeyEvent.KEYCODE_EQUALS, "[" to KeyEvent.KEYCODE_LEFT_BRACKET,
        "]" to KeyEvent.KEYCODE_RIGHT_BRACKET, "\\" to KeyEvent.KEYCODE_BACKSLASH, ";" to KeyEvent.KEYCODE_SEMICOLON,
        "'" to KeyEvent.KEYCODE_APOSTROPHE, "`" to KeyEvent.KEYCODE_GRAVE, "," to KeyEvent.KEYCODE_COMMA,
        "." to KeyEvent.KEYCODE_PERIOD, "/" to KeyEvent.KEYCODE_SLASH,
        "numdiv" to KeyEvent.KEYCODE_NUMPAD_DIVIDE, "nummul" to KeyEvent.KEYCODE_NUMPAD_MULTIPLY,
        "numsub" to KeyEvent.KEYCODE_NUMPAD_SUBTRACT, "numadd" to KeyEvent.KEYCODE_NUMPAD_ADD,
        "numdec" to KeyEvent.KEYCODE_NUMPAD_DOT,
    )

    fun code(name: String): Int? {
        named[name]?.let { return it }
        if (name.length == 1) {
            val c = name[0]
            if (c in 'a'..'z') return KeyEvent.KEYCODE_A + (c - 'a')
            if (c in '0'..'9') return KeyEvent.KEYCODE_0 + (c - '0')
        }
        if (name.startsWith("num") && name.length == 4 && name[3].isDigit()) return KeyEvent.KEYCODE_NUMPAD_0 + (name[3] - '0')
        if (name.startsWith("f")) name.substring(1).toIntOrNull()?.let { if (it in 1..12) return KeyEvent.KEYCODE_F1 + it - 1 }
        return null
    }

    fun meta(code: Int) = when (code) {
        KeyEvent.KEYCODE_CTRL_LEFT -> KeyEvent.META_CTRL_ON or KeyEvent.META_CTRL_LEFT_ON
        KeyEvent.KEYCODE_CTRL_RIGHT -> KeyEvent.META_CTRL_ON or KeyEvent.META_CTRL_RIGHT_ON
        KeyEvent.KEYCODE_SHIFT_LEFT -> KeyEvent.META_SHIFT_ON or KeyEvent.META_SHIFT_LEFT_ON
        KeyEvent.KEYCODE_SHIFT_RIGHT -> KeyEvent.META_SHIFT_ON or KeyEvent.META_SHIFT_RIGHT_ON
        KeyEvent.KEYCODE_ALT_LEFT -> KeyEvent.META_ALT_ON or KeyEvent.META_ALT_LEFT_ON
        KeyEvent.KEYCODE_ALT_RIGHT -> KeyEvent.META_ALT_ON or KeyEvent.META_ALT_RIGHT_ON
        KeyEvent.KEYCODE_META_LEFT -> KeyEvent.META_META_ON or KeyEvent.META_META_LEFT_ON
        KeyEvent.KEYCODE_META_RIGHT -> KeyEvent.META_META_ON or KeyEvent.META_META_RIGHT_ON
        else -> 0
    }
}

// =============================================================== display ==

/** Display geometry straight from the display service (works without an app context). */
object DisplayReader {
    data class Info(val w: Int, val h: Int, val rotation: Int, val layerStack: Int, val dpi: Int)

    private val dm: Any? by lazy { Svc.get("display", "android.hardware.display.IDisplayManager") }

    fun get(): Info {
        val m = dm ?: throw IllegalStateException("no display service")
        val di = m.javaClass.getMethod("getDisplayInfo", Int::class.javaPrimitiveType).invoke(m, 0)
            ?: throw IllegalStateException("no display 0")
        val c = di.javaClass
        fun f(n: String) = c.getField(n).getInt(di)
        return Info(f("logicalWidth"), f("logicalHeight"), f("rotation"), f("layerStack"), f("logicalDensityDpi"))
    }
}

/**
 * Mirrors display 0 without MediaProjection (no consent prompt).
 *
 * Android changes how this works every few releases, so several methods are
 * tried in order; if one yields no frames, [noFrames] moves on to the next.
 *   layers  - SurfaceFlinger display showing display 0's layer stack (like screenrecord): Android 14+
 *   config  - IDisplayManager + VirtualDisplayConfig (auto-mirror, WM mirroring): Android 13+
 *   static  - DisplayManager.createVirtualDisplay(name, w, h, mirrorId, surface): Android 14
 *   surface - SurfaceControl.createDisplay + transaction: Android 5 - 13 (removed in 17)
 */
class ShellCapture : CaptureSource {
    private val methods: List<String> = buildList {
        if (Build.VERSION.SDK_INT >= 34) { add("static"); add("config"); add("layers"); add("surface") }
        else { add("surface"); if (Build.VERSION.SDK_INT >= 33) add("config") }
    }

    companion object {
        @Volatile private var working: String? = null // remembered for later sessions
    }

    private var index = methods.indexOf(working ?: "").coerceAtLeast(0)
    private var vd: VirtualDisplay? = null
    private var sc: IBinder? = null
    private var layers: IBinder? = null
    private var cb: Any? = null
    private var dm: Any? = null
    private var surface: Surface? = null
    private var scSize = Rect()
    private var videoRect = Rect()
    private var last = IntArray(3)

    override fun displaySize(): Triple<Int, Int, Int> {
        val d = DisplayReader.get()
        return Triple(d.w, d.h, d.dpi)
    }

    override fun attach(surface: Surface, w: Int, h: Int, dpi: Int): Boolean {
        last = intArrayOf(w, h, dpi)
        while (index < methods.size) {
            release()
            this.surface = surface
            val m = methods[index]
            try {
                if (create(m, surface, w, h, dpi)) {
                    ShellMain.log("capture via $m")
                    return true
                }
            } catch (e: Throwable) {
                ShellMain.log("capture $m: ${(e as? java.lang.reflect.InvocationTargetException)?.targetException ?: e}")
            }
            index++
        }
        index = 0
        return false
    }

    /** No picture from the current method: try the next one (false = none works here). */
    override fun noFrames(surface: Surface): Boolean? {
        if (!Power.interactive()) return null // screen asleep: nothing to mirror yet
        ShellMain.log("capture ${methods.getOrNull(index)} gave no frames")
        index++
        if (index >= methods.size) {
            index = 0
            ShellMain.captureWorks = false
            return false
        }
        return attach(surface, last[0], last[1], last[2])
    }

    override fun gotFrames() {
        working = methods.getOrNull(index)
        ShellMain.captureWorks = true
    }

    private fun create(m: String, surface: Surface, w: Int, h: Int, dpi: Int): Boolean = when (m) {
        "layers" -> {
            val d = DisplayReader.get()
            scSize = Rect(0, 0, d.w, d.h)
            videoRect = Rect(0, 0, w, h)
            val dc = Power.displayControlClass()
            val token = dc.getMethod("createVirtualDisplay", String::class.java, Boolean::class.javaPrimitiveType)
                .invoke(null, "ecosystem", false) as IBinder
            layers = token
            transaction(token, surface, d.layerStack)
            true
        }
        "config" -> {
            val mgr = Svc.get("display", "android.hardware.display.IDisplayManager") ?: throw IllegalStateException("no display service")
            val bc = Class.forName("android.hardware.display.VirtualDisplayConfig\$Builder")
            val b = bc.getConstructor(String::class.java, Int::class.javaPrimitiveType, Int::class.javaPrimitiveType, Int::class.javaPrimitiveType)
                .newInstance("ecosystem", w, h, dpi.coerceAtLeast(1))
            bc.getMethod("setFlags", Int::class.javaPrimitiveType).invoke(b, 16) // VIRTUAL_DISPLAY_FLAG_AUTO_MIRROR
            bc.getMethod("setSurface", Surface::class.java).invoke(b, surface)
            bc.getMethod("setDisplayIdToMirror", Int::class.javaPrimitiveType).invoke(b, 0)
            try {
                bc.getMethod("setWindowManagerMirroringEnabled", Boolean::class.javaPrimitiveType).invoke(b, true)
            } catch (_: NoSuchMethodException) {
            }
            val config = bc.getMethod("build").invoke(b)
            val cbc = Class.forName("android.hardware.display.DisplayManagerGlobal\$VirtualDisplayCallback")
            val ctor = cbc.declaredConstructors.first { it.parameterTypes.size == 2 }
            ctor.isAccessible = true
            val callback = ctor.newInstance(null, null)
            val create = mgr.javaClass.methods.first { it.name == "createVirtualDisplay" && it.parameterTypes.size == 4 }
            val id = create.invoke(mgr, config, callback, null, "com.android.shell") as Int
            if (id < 0) throw IllegalStateException("display id $id")
            dm = mgr
            cb = callback
            true
        }
        "static" -> {
            val f = android.hardware.display.DisplayManager::class.java.getMethod(
                "createVirtualDisplay", String::class.java, Int::class.javaPrimitiveType,
                Int::class.javaPrimitiveType, Int::class.javaPrimitiveType, Surface::class.java,
            )
            vd = f.invoke(null, "ecosystem", w, h, 0, surface) as VirtualDisplay?
            vd != null
        }
        else -> {
            val d = DisplayReader.get()
            scSize = Rect(0, 0, d.w, d.h)
            videoRect = Rect(0, 0, w, h)
            val cls = Class.forName("android.view.SurfaceControl")
            val secure = Build.VERSION.SDK_INT < 30 || (Build.VERSION.SDK_INT == 30 && Build.VERSION.CODENAME != "S")
            val token = cls.getMethod("createDisplay", String::class.java, Boolean::class.javaPrimitiveType)
                .invoke(null, "ecosystem", secure) as IBinder
            sc = token
            configure(token, surface, d.layerStack)
            true
        }
    }

    private fun configure(token: IBinder, s: Surface?, layerStack: Int) {
        val cls = Class.forName("android.view.SurfaceControl")
        cls.getMethod("openTransaction").invoke(null)
        try {
            cls.getMethod("setDisplaySurface", IBinder::class.java, Surface::class.java).invoke(null, token, s)
            cls.getMethod("setDisplayProjection", IBinder::class.java, Int::class.javaPrimitiveType, Rect::class.java, Rect::class.java)
                .invoke(null, token, 0, scSize, videoRect)
            cls.getMethod("setDisplayLayerStack", IBinder::class.java, Int::class.javaPrimitiveType).invoke(null, token, layerStack)
        } finally {
            cls.getMethod("closeTransaction").invoke(null)
        }
    }

    /** Points a SurfaceFlinger display at [s], showing [layerStack] scaled into the video size. */
    private fun transaction(token: IBinder, s: Surface?, layerStack: Int) {
        val tc = Class.forName("android.view.SurfaceControl\$Transaction")
        val t = tc.getConstructor().newInstance()
        tc.getMethod("setDisplaySurface", IBinder::class.java, Surface::class.java).invoke(t, token, s)
        tc.getMethod("setDisplayProjection", IBinder::class.java, Int::class.javaPrimitiveType, Rect::class.java, Rect::class.java)
            .invoke(t, token, 0, scSize, videoRect)
        tc.getMethod("setDisplayLayerStack", IBinder::class.java, Int::class.javaPrimitiveType).invoke(t, token, layerStack)
        tc.getMethod("apply").invoke(t)
    }

    private fun setVdSurface(s: Surface?) {
        val m = dm ?: return
        m.javaClass.methods.first { it.name == "setVirtualDisplaySurface" }.invoke(m, cb, s)
    }

    override fun refresh() {
        val s = surface ?: return
        try {
            vd?.let {
                it.surface = null
                it.surface = s
            }
            if (cb != null) {
                setVdSurface(null)
                setVdSurface(s)
            }
            sc?.let { configure(it, s, DisplayReader.get().layerStack) }
            layers?.let {
                val ls = DisplayReader.get().layerStack
                transaction(it, null, ls)
                transaction(it, s, ls)
            }
        } catch (_: Exception) {
        }
    }

    override fun detach(surface: Surface) = release()

    private fun release() {
        try {
            vd?.release()
        } catch (_: Exception) {
        }
        vd = null
        val m = dm
        if (m != null && cb != null) {
            try {
                m.javaClass.methods.first { it.name == "releaseVirtualDisplay" }.invoke(m, cb)
            } catch (_: Exception) {
            }
        }
        dm = null
        cb = null
        sc?.let {
            try {
                Class.forName("android.view.SurfaceControl").getMethod("destroyDisplay", IBinder::class.java).invoke(null, it)
            } catch (_: Exception) {
            }
        }
        sc = null
        layers?.let {
            try {
                Power.displayControlClass().getMethod("destroyVirtualDisplay", IBinder::class.java).invoke(null, it)
            } catch (_: Throwable) {
            }
        }
        layers = null
        surface = null
    }
}

// ================================================================= power ==

object Power {
    private val pm: Any? by lazy { Svc.get("power", "android.os.IPowerManager") }

    fun interactive(): Boolean = try {
        pm!!.javaClass.getMethod("isInteractive").invoke(pm) as Boolean
    } catch (_: Exception) {
        true
    }

    val supported: Boolean by lazy {
        try {
            tokens().isNotEmpty()
        } catch (_: Throwable) {
            false
        }
    }

    /** Turns the physical panel off/on while Android keeps drawing (and mirroring) normally. */
    fun panel(on: Boolean): Boolean {
        return try {
            val set = Class.forName("android.view.SurfaceControl")
                .getMethod("setDisplayPowerMode", IBinder::class.java, Int::class.javaPrimitiveType)
            val t = tokens()
            for (token in t) set.invoke(null, token, if (on) 2 else 0) // POWER_MODE_NORMAL / OFF
            t.isNotEmpty()
        } catch (e: Throwable) {
            ShellMain.log("panel power: $e")
            false
        }
    }

    private var cached: List<IBinder>? = null

    @Synchronized
    private fun tokens(): List<IBinder> {
        cached?.let { return it }
        val sc = Class.forName("android.view.SurfaceControl")
        val found: List<IBinder> = try {
            val ids = sc.getMethod("getPhysicalDisplayIds").invoke(null) as LongArray
            val get = sc.getMethod("getPhysicalDisplayToken", Long::class.javaPrimitiveType)
            ids.toList().mapNotNull { get.invoke(null, it) as IBinder? }
        } catch (_: Exception) {
            try {
                val dc = displayControlClass()
                val ids = dc.getMethod("getPhysicalDisplayIds").invoke(null) as LongArray
                val get = dc.getMethod("getPhysicalDisplayToken", Long::class.javaPrimitiveType)
                ids.toList().mapNotNull { get.invoke(null, it) as IBinder? }
            } catch (_: Throwable) {
                try {
                    listOfNotNull(sc.getMethod("getInternalDisplayToken").invoke(null) as IBinder?)
                } catch (_: Exception) {
                    try {
                        listOfNotNull(sc.getMethod("getBuiltInDisplay", Int::class.javaPrimitiveType).invoke(null, 0) as IBinder?)
                    } catch (_: Exception) {
                        emptyList()
                    }
                }
            }
        }
        cached = found
        return found
    }

    private var dcClass: Class<*>? = null

    @Synchronized
    fun displayControlClass(): Class<*> = dcClass ?: displayControl().also { dcClass = it }

    /** Android 14+ moved the physical display tokens to services.jar's DisplayControl. */
    private fun displayControl(): Class<*> {
        val factory = Class.forName("com.android.internal.os.ClassLoaderFactory")
        val create = factory.getDeclaredMethod(
            "createClassLoader", String::class.java, String::class.java, String::class.java,
            ClassLoader::class.java, Int::class.javaPrimitiveType, Boolean::class.javaPrimitiveType, String::class.java,
        )
        val loader = create.invoke(null, "/system/framework/services.jar", null, null,
            ClassLoader.getSystemClassLoader(), 0, true, null) as ClassLoader
        val cls = loader.loadClass("com.android.server.display.DisplayControl")
        val load = Runtime::class.java.getDeclaredMethod("loadLibrary0", Class::class.java, String::class.java)
        load.isAccessible = true
        load.invoke(Runtime.getRuntime(), cls, "android_servers")
        return cls
    }
}

object Svc {
    fun get(name: String, iface: String): Any? = try {
        val binder = Class.forName("android.os.ServiceManager").getMethod("getService", String::class.java)
            .invoke(null, name) as IBinder?
        if (binder == null) null
        else Class.forName("$iface\$Stub").getMethod("asInterface", IBinder::class.java).invoke(null, binder)
    } catch (e: Exception) {
        ShellMain.log("service $name: $e")
        null
    }
}

/** Framework code expects an app process; give it the minimum (same idea as scrcpy's workarounds). */
object Workarounds {
    /** The process's ActivityThread (null if it couldn't be made). */
    @Volatile var thread: Any? = null
        private set

    /** The system context, for framework classes that need one (sound capture). */
    fun systemContext(): android.content.Context? = try {
        thread?.let { Class.forName("android.app.ActivityThread").getDeclaredMethod("getSystemContext").invoke(it) }
            as android.content.Context?
    } catch (e: Throwable) {
        ShellMain.log("system context: $e")
        null
    }

    fun apply() {
        try {
            val at = Class.forName("android.app.ActivityThread")
            val ctor = at.getDeclaredConstructor()
            ctor.isAccessible = true
            val thread = ctor.newInstance()
            this.thread = thread
            at.getDeclaredField("sCurrentActivityThread").apply { isAccessible = true }.set(null, thread)
            at.getDeclaredField("mSystemThread").apply { isAccessible = true }.setBoolean(thread, true)
            if (Build.VERSION.SDK_INT >= 31) {
                try {
                    val cc = Class.forName("android.app.ConfigurationController")
                    val internal = Class.forName("android.app.ActivityThreadInternal")
                    val c = cc.getDeclaredConstructor(internal).apply { isAccessible = true }.newInstance(thread)
                    at.getDeclaredField("mConfigurationController").apply { isAccessible = true }.set(thread, c)
                } catch (_: Throwable) {
                }
            }
        } catch (e: Throwable) {
            ShellMain.log("workarounds: $e")
        }
    }
}
