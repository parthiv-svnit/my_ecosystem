package com.example.my_ecosystem

import android.content.BroadcastReceiver
import android.content.ClipData
import android.content.ClipboardManager
import android.content.Context
import android.content.Intent
import android.content.IntentFilter
import android.graphics.Point
import android.hardware.display.DisplayManager
import android.media.AudioAttributes
import android.media.AudioManager
import android.media.Ringtone
import android.media.RingtoneManager
import android.os.Build
import android.os.Handler
import android.os.Looper
import android.util.Base64
import android.util.DisplayMetrics
import android.view.Display
import android.view.KeyCharacterMap
import android.view.Surface
import org.json.JSONObject
import java.io.BufferedInputStream
import java.io.BufferedOutputStream
import java.io.IOException
import java.io.InputStream
import java.io.OutputStream
import java.net.InetAddress
import java.net.ServerSocket
import java.net.Socket
import java.security.SecureRandom
import kotlin.concurrent.thread

/**
 * Lets a paired device see and control this phone.
 *
 * Listens on 127.0.0.1 only: the Dart node authenticates the remote device
 * (TLS + pairing) and forwards the channel here with our token.
 *
 * With direct access (the [ShellMain] helper a paired PC starts over USB once
 * per boot) sessions go straight to it: no "Start now" prompt, real touch and
 * key events, the phone's screen can stay off. Otherwise: MediaProjection
 * (one consent per boot - or none when a PC granted it once over USB) and the
 * Accessibility service for input.
 */
object ScreenHost {
    var port = 0
        private set
    val token: String = ByteArray(16).also { SecureRandom().nextBytes(it) }.joinToString("") { "%02x".format(it) }
    private var server: ServerSocket? = null
    lateinit var app: Context
        private set
    @Volatile private var currentVideo: VideoStream? = null
    private val main = Handler(Looper.getMainLooper())

    @Synchronized
    fun start(context: Context): Int {
        app = context.applicationContext
        if (server != null) return port
        val s = ServerSocket(0, 50, InetAddress.getByName("127.0.0.1"))
        server = s
        port = s.localPort
        thread(name = "ecosystem-host", isDaemon = true) {
            while (true) {
                val c = try {
                    s.accept()
                } catch (_: IOException) {
                    break
                }
                thread(isDaemon = true) { handle(c) }
            }
        }
        return port
    }

    private fun handle(sock: Socket) {
        try {
            sock.tcpNoDelay = true
            sock.soTimeout = 10000
            val input = BufferedInputStream(sock.getInputStream(), 1 shl 16)
            val out = BufferedOutputStream(sock.getOutputStream(), 1 shl 16)
            val line = VideoStream.readLine(input)
            if (!line.startsWith("HELLO ")) throw IOException("bad hello")
            val hello = JSONObject(line.substring(6))
            if (hello.optString("token") != token) {
                out.write("ERR bad_token\n".toByteArray()); out.flush(); sock.close(); return
            }
            sock.soTimeout = 0
            hello.remove("token")
            when (hello.optString("ch")) {
                "video" -> video(sock, input, out, hello)
                "control" -> control(sock, input, out, hello)
                else -> {
                    out.write("ERR unsupported_channel\n".toByteArray()); out.flush(); sock.close()
                }
            }
        } catch (_: Exception) {
            try {
                sock.close()
            } catch (_: Exception) {
            }
        }
    }

    fun displaySize(): Triple<Int, Int, Int> {
        val dm = app.getSystemService(DisplayManager::class.java)
        val d = dm.getDisplay(Display.DEFAULT_DISPLAY)
        val p = Point()
        @Suppress("DEPRECATION")
        d.getRealSize(p)
        val m = DisplayMetrics()
        @Suppress("DEPRECATION")
        d.getRealMetrics(m)
        return Triple(p.x, p.y, m.densityDpi)
    }

    fun info(ch: String): JSONObject {
        val (w, h, _) = displaySize()
        return JSONObject().put("platform", "android").put("ch", ch).put("screen_w", w).put("screen_h", h)
            .put("h264", true).put("model", Build.MODEL).put("direct", false)
    }

    private fun writeLine(out: OutputStream, s: String) {
        synchronized(out) {
            out.write("$s\n".toByteArray())
            out.flush()
        }
    }

    /** Copies bytes one way until either side closes, then closes both. */
    private fun pipe(name: String, from: InputStream, to: OutputStream, close: () -> Unit) =
        thread(name = name, isDaemon = true) {
            val buf = ByteArray(64 * 1024)
            try {
                while (true) {
                    val n = from.read(buf)
                    if (n < 0) break
                    to.write(buf, 0, n)
                    to.flush()
                }
            } catch (_: Exception) {
            } finally {
                close()
            }
        }

    // ================================================================ video ==

    private fun video(sock: Socket, input: InputStream, out: OutputStream, hello: JSONObject) {
        val helper = ShellLink.ping()
        // The helper mirrors by itself unless this Android doesn't allow it (then we capture, still prompt-free).
        val direct = if (helper != null && helper.optBoolean("capture", true)) ShellLink.open(app, "video", hello) else null
        SessionLocks.acquire(app)
        try {
            if (direct != null) {
                // Direct access: the helper encodes; we only relay bytes (same wire format).
                val (s, ok) = direct
                writeLine(out, ok)
                val closeAll = {
                    try { s.close() } catch (_: Exception) {}
                    try { sock.close() } catch (_: Exception) {}
                }
                val up = pipe("direct-up", input, s.getOutputStream(), closeAll)
                pipe("direct-down", s.getInputStream(), out, closeAll).join()
                up.join(2000)
                return
            }
            writeLine(out, "OK " + info("video").put("codec", "h264").put("direct", helper != null))
            val stream = VideoStream(sock, input, out, hello, ProjectionSource(hello.optString("peer", "Your device")))
            currentVideo?.close() // one MediaProjection viewer at a time; the newest wins
            currentVideo = stream
            // with the helper running, it still wakes the phone and can keep its panel dark
            val keep = if (helper != null) ShellLink.open(app, "session", hello) else null
            Projection.users(+1)
            try {
                stream.run()
            } finally {
                Projection.users(-1)
                try { keep?.first?.close() } catch (_: Exception) {}
            }
        } finally {
            SessionLocks.release()
        }
    }

    /** MediaProjection as a [CaptureSource] (asks for consent when needed). */
    private class ProjectionSource(private val peer: String) : CaptureSource {
        override fun prepare(stream: VideoStream): Boolean {
            if (Projection.active) return true
            stream.status(if (Projection.autoConsent(app)) "starting" else "waiting_consent")
            Projection.requestConsent(app, peer)
            val t0 = System.currentTimeMillis()
            while (stream.running && !Projection.active && System.currentTimeMillis() - t0 < 120_000) {
                Thread.sleep(150)
            }
            if (Projection.active) return true
            if (stream.running) {
                stream.status("denied")
                Thread.sleep(1500)
            }
            return false
        }

        override fun displaySize() = ScreenHost.displaySize()
        override fun attach(surface: Surface, w: Int, h: Int, dpi: Int) = Projection.attach(surface, w, h, dpi)
        override fun detach(surface: Surface) = Projection.detach(surface)
        override fun refresh() = Projection.refresh()
        override val alive get() = Projection.active
    }

    // ============================================================== control ==

    private fun control(sock: Socket, input: InputStream, out: OutputStream, hello: JSONObject) {
        val allowInput = hello.optBoolean("allow_input", true)
        val direct = if (allowInput) ShellLink.open(app, "control", hello) else null
        // Tell the viewer how input works here, so "touches do nothing" always has a reason on screen.
        fun inputMode() = when {
            !allowInput -> "off"
            InputService.instance != null -> "accessibility"
            else -> "none"
        }
        val ok = if (direct != null) {
            try {
                "OK " + JSONObject(direct.second.substringAfter(' ', "{}")).put("input", "direct")
            } catch (_: Exception) {
                direct.second
            }
        } else {
            "OK " + info("control").put("input", inputMode())
        }
        writeLine(out, ok)
        var reported = if (direct != null) "direct" else inputMode()
        val helperOut = direct?.first?.getOutputStream()
        val useHelper = java.util.concurrent.atomic.AtomicBoolean(direct != null)
        val closeAll = {
            try { direct?.first?.close() } catch (_: Exception) {}
            try { sock.close() } catch (_: Exception) {}
        }
        if (direct != null) {
            // helper -> viewer (PONG ...); "ERR inject_denied" switches input to Accessibility
            thread(name = "direct-ctl", isDaemon = true) {
                try {
                    val hin = direct.first.getInputStream()
                    while (true) {
                        val l = VideoStream.readLine(hin)
                        if (l.startsWith("ERR inject_denied")) {
                            useHelper.set(false)
                            writeLine(out, "INFO " + JSONObject().put("input", inputMode()))
                        } else {
                            writeLine(out, l)
                        }
                    }
                } catch (_: Exception) {
                }
            }
        }
        val local = LocalControl(allowInput)
        try {
            while (true) {
                val line = VideoStream.readLine(input)
                if (line.isEmpty()) continue
                val cmd = line.substringBefore(':').uppercase()
                when {
                    cmd == "PING" -> writeLine(out, "PONG:" + line.substringAfter(':', ""))
                    cmd == "CLIP" -> local.handle(line)
                    // "find my phone" isn't control: it works with control turned off too
                    cmd == "RING" -> ring(line.substringAfter(':', "").trim() != "off")
                    !allowInput -> {}
                    useHelper.get() && helperOut != null -> {
                        if (cmd == "TYPE" && !typeable(line.substringAfter(':', ""))) {
                            // characters the key map can't type (emoji, other scripts): paste them
                            setClipboard(line.substringAfter(':', ""))
                            Thread.sleep(40)
                            sendTo(helperOut, "KEY:paste")
                        } else {
                            sendTo(helperOut, line)
                        }
                    }
                    else -> {
                        val now = inputMode()
                        if (now != reported) {
                            reported = now
                            writeLine(out, "INFO " + JSONObject().put("input", now))
                        }
                        local.handle(line)
                    }
                }
            }
        } catch (_: Exception) {
        } finally {
            InputService.instance?.cancelTouch()
            closeAll()
        }
    }

    // ================================================================= ring ==

    private var ringtone: Ringtone? = null
    private var alarmVolume = -1 // the user's alarm volume while we ring at full volume
    private var ringStopper: BroadcastReceiver? = null

    /**
     * "Find my phone": the ringtone at full volume for 20 s, through the alarm stream so it
     * sounds even on silent. The power button (the screen going on or off) or unlocking the
     * phone stops it, and so does `RING:off`.
     */
    private fun ring(on: Boolean) {
        main.post {
            val audio = app.getSystemService(AudioManager::class.java)
            try {
                ringtone?.stop()
            } catch (_: Exception) {
            }
            ringtone = null
            ringStopper?.let {
                try {
                    app.unregisterReceiver(it)
                } catch (_: Exception) {
                }
            }
            ringStopper = null
            if (alarmVolume >= 0) {
                try {
                    audio.setStreamVolume(AudioManager.STREAM_ALARM, alarmVolume, 0)
                } catch (_: Exception) {
                }
                alarmVolume = -1
            }
            if (!on) return@post
            try {
                val uri = RingtoneManager.getActualDefaultRingtoneUri(app, RingtoneManager.TYPE_RINGTONE)
                    ?: RingtoneManager.getDefaultUri(RingtoneManager.TYPE_ALARM)
                val r = RingtoneManager.getRingtone(app, uri) ?: return@post
                r.audioAttributes = AudioAttributes.Builder()
                    .setUsage(AudioAttributes.USAGE_ALARM)
                    .setContentType(AudioAttributes.CONTENT_TYPE_SONIFICATION)
                    .build()
                if (Build.VERSION.SDK_INT >= 28) r.isLooping = true
                alarmVolume = audio.getStreamVolume(AudioManager.STREAM_ALARM)
                try {
                    audio.setStreamVolume(AudioManager.STREAM_ALARM, audio.getStreamMaxVolume(AudioManager.STREAM_ALARM), 0)
                } catch (_: Exception) {
                }
                r.play()
                ringtone = r
                val stopper = object : BroadcastReceiver() {
                    override fun onReceive(c: Context, i: Intent) = ring(false)
                }
                val filter = IntentFilter(Intent.ACTION_USER_PRESENT).apply {
                    addAction(Intent.ACTION_SCREEN_ON)
                    addAction(Intent.ACTION_SCREEN_OFF)
                }
                if (Build.VERSION.SDK_INT >= 33) {
                    app.registerReceiver(stopper, filter, Context.RECEIVER_NOT_EXPORTED)
                } else {
                    app.registerReceiver(stopper, filter)
                }
                ringStopper = stopper
                main.postDelayed({ if (ringtone === r) ring(false) }, 20_000)
            } catch (_: Exception) {
            }
        }
    }

    private fun sendTo(o: OutputStream, line: String) {
        synchronized(o) {
            o.write("$line\n".toByteArray())
            o.flush()
        }
    }

    private val charMap by lazy { KeyCharacterMap.load(KeyCharacterMap.VIRTUAL_KEYBOARD) }
    private fun typeable(t: String) = t.isEmpty() || charMap.getEvents(t.toCharArray()) != null

    fun setClipboard(text: String) {
        main.post {
            try {
                app.getSystemService(ClipboardManager::class.java).setPrimaryClip(ClipData.newPlainText("Ecosystem", text))
            } catch (_: Exception) {
            }
        }
    }

    /** Input through the Accessibility service (no direct access). */
    private class LocalControl(private val allowInput: Boolean) {
        fun handle(line: String) {
            val cmd = line.substringBefore(':').uppercase()
            val v = line.substringAfter(':', "")
            if (cmd == "CLIP") {
                setClipboard(String(Base64.decode(v, Base64.DEFAULT), Charsets.UTF_8))
                return
            }
            if (!allowInput) return
            val svc = InputService.instance
            val (sw, sh, _) = displaySize()
            fun px(nx: String, ny: String) = Pair(nx.toFloat() * (sw - 1), ny.toFloat() * (sh - 1))
            when (cmd) {
                "TOUCH" -> {
                    val p = v.split(',')
                    // Accessibility gestures are single-finger: only the first pointer is used.
                    if (p.size >= 4 && (p[1].toIntOrNull() ?: 0) == 0) {
                        val (x, y) = px(p[2], p[3])
                        svc?.touch(p[0], x, y)
                    }
                }
                "SCROLL", "HSCROLL" -> {
                    val p = v.split(',')
                    val n = p[0].toFloatOrNull() ?: 0f
                    val (x, y) = if (p.size >= 3) px(p[1], p[2]) else Pair(sw / 2f, sh / 2f)
                    svc?.scroll(if (cmd == "SCROLL") n else 0f, if (cmd == "HSCROLL") n else 0f, x, y)
                }
                "ACTION" -> action(v.trim().lowercase(), svc)
                "TYPE" -> svc?.typeText(v)
                "KEY" -> svc?.key(v.trim().lowercase())
                "RELEASE" -> svc?.cancelTouch()
            }
        }

        private fun action(name: String, svc: InputService?) {
            val audio = app.getSystemService(AudioManager::class.java)
            when (name) {
                "volup" -> audio.adjustStreamVolume(AudioManager.STREAM_MUSIC, AudioManager.ADJUST_RAISE, AudioManager.FLAG_SHOW_UI)
                "voldown" -> audio.adjustStreamVolume(AudioManager.STREAM_MUSIC, AudioManager.ADJUST_LOWER, AudioManager.FLAG_SHOW_UI)
                "mute" -> audio.adjustStreamVolume(AudioManager.STREAM_MUSIC, AudioManager.ADJUST_TOGGLE_MUTE, AudioManager.FLAG_SHOW_UI)
                else -> svc?.global(name)
            }
        }
    }
}
