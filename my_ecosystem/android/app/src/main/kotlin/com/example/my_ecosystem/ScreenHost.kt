package com.example.my_ecosystem

import android.Manifest
import android.content.BroadcastReceiver
import android.content.ClipData
import android.content.ClipboardManager
import android.content.Context
import android.content.Intent
import android.content.IntentFilter
import android.content.pm.PackageManager
import android.graphics.Point
import android.hardware.display.DisplayManager
import android.media.AudioAttributes
import android.media.AudioFormat
import android.media.AudioManager
import android.media.AudioPlaybackCaptureConfiguration
import android.media.AudioRecord
import android.media.MediaRecorder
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
 * Lets a paired device see, hear and control this phone, and find it.
 *
 * Listens on 127.0.0.1 only: the Dart node authenticates the remote device
 * (TLS + pairing) and forwards the channel here with our token, plus what
 * that device may do (`allow_input`, `allow_find`).
 *
 * With direct access (the [ShellMain] helper a paired PC starts over USB; it
 * lasts until the phone restarts) sessions go straight to it: no "Start now"
 * prompt, real touch and key events, the phone's screen can stay off, and its
 * sound. Otherwise: MediaProjection (one consent per boot - or none when a PC
 * granted it once over USB) and the Accessibility service for input.
 *
 * Every OK says how things work here (`direct_state`, `input`, `audio`), so
 * the viewer can always explain what's missing and what fixes it.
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
                "audio" -> audio(sock, input, out, hello)
                "find" -> FindHost.serve(app, sock, input, out, hello)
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

    fun granted(permission: String) = app.checkSelfPermission(permission) == PackageManager.PERMISSION_GRANTED

    /** How this phone's sound can reach a viewer: through the helper, playback capture, or not at all. */
    private fun audioMode(helper: JSONObject?): String = when {
        helper?.optBoolean("audio") == true -> "direct"
        Build.VERSION.SDK_INT >= 29 && granted(Manifest.permission.RECORD_AUDIO) && AudioStream.supported() -> "capture"
        else -> "none"
    }

    /** What a viewer is told about this phone (merged into the helper's own OK when it answers). */
    private fun about(helper: JSONObject?) = JSONObject()
        .put("direct", helper != null)
        .put("direct_state", ShellLink.reportedState(app, helper))
        .put("auto_consent", Projection.autoConsent(app))
        .put("audio", audioMode(helper))
        .put("sdk", Build.VERSION.SDK_INT)
        .put("maker", Build.MANUFACTURER.lowercase())

    fun info(ch: String, helper: JSONObject? = null): JSONObject {
        val (w, h, _) = displaySize()
        return merge(JSONObject().put("platform", "android").put("ch", ch).put("screen_w", w).put("screen_h", h)
            .put("h264", true).put("model", Build.MODEL), about(helper))
    }

    private fun merge(into: JSONObject, from: JSONObject): JSONObject {
        for (k in from.keys()) into.put(k, from.get(k))
        return into
    }

    /** The helper's `OK {...}` with what the app knows added. */
    private fun okWith(helperOk: String, extra: JSONObject): String = try {
        "OK " + merge(JSONObject(helperOk.substringAfter(' ', "{}")), extra)
    } catch (_: Exception) {
        helperOk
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

    /** Hands a viewer's channel to the helper: we only relay bytes (same wire format both ways). */
    private fun relay(direct: Pair<Socket, String>, sock: Socket, input: InputStream, out: OutputStream, ok: String) {
        val s = direct.first
        writeLine(out, ok)
        val closeAll = {
            try { s.close() } catch (_: Exception) {}
            try { sock.close() } catch (_: Exception) {}
        }
        val up = pipe("direct-up", input, s.getOutputStream(), closeAll)
        pipe("direct-down", s.getInputStream(), out, closeAll).join()
        up.join(2000)
    }

    // ================================================================ video ==

    private fun video(sock: Socket, input: InputStream, out: OutputStream, hello: JSONObject) {
        if (hello.optString("source") == "camera") return FindHost.camera(app, sock, input, out, hello)
        if (hello.optString("display") == "dex") {
            // the desktop display (DeX) is the helper's: only direct access can make one
            val helper = ShellLink.ensure(app)
            val link = if (helper != null) ShellLink.open(app, "video", hello) else null
            if (link == null) {
                writeLine(out, "ERR dex_needs_direct")
                sock.close()
                return
            }
            SessionLocks.acquire(app)
            try {
                relay(link, sock, input, out, okWith(link.second, about(helper)))
            } finally {
                SessionLocks.release()
            }
            return
        }
        // (started again first when adbd took it along, e.g. as the cable came out)
        val helper = ShellLink.ensure(app)
        // The helper mirrors by itself unless this Android doesn't allow it (then we capture, still prompt-free).
        val direct = if (helper != null && helper.optBoolean("capture", true)) ShellLink.open(app, "video", hello) else null
        SessionLocks.acquire(app)
        try {
            if (direct != null) {
                relay(direct, sock, input, out, okWith(direct.second, about(helper)))
                return
            }
            writeLine(out, "OK " + info("video", helper).put("codec", "h264"))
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
            val auto = Projection.autoConsent(app)
            stream.status(if (auto) "starting" else "waiting_consent")
            Projection.requestConsent(app, peer)
            val t0 = System.currentTimeMillis()
            var told = !auto
            while (stream.running && !Projection.active && System.currentTimeMillis() - t0 < 120_000) {
                Thread.sleep(150)
                if (!told && System.currentTimeMillis() - t0 > 6_000) {
                    // Android didn't let it start on its own: the notification asks for a tap
                    told = true
                    stream.status("waiting_tap")
                }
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

    // ================================================================ audio ==

    /**
     * The phone's sound (`source: output`): the helper records everything it
     * plays, prompt-free (Android 11+). Without the helper, Android's playback
     * capture works while the screen is shared through the projection (apps
     * may opt out of it). `source: mic` is the microphone, for finding a lost
     * phone only ([FindHost]).
     */
    private fun audio(sock: Socket, input: InputStream, out: OutputStream, hello: JSONObject) {
        if (hello.optString("source") == "mic") return FindHost.microphone(app, sock, input, out, hello)
        val helper = ShellLink.ensure(app)
        if (helper?.optBoolean("audio") == true) {
            val direct = ShellLink.open(app, "audio", hello)
            if (direct != null) {
                SessionLocks.acquire(app)
                try {
                    relay(direct, sock, input, out, direct.second)
                } finally {
                    SessionLocks.release()
                }
                return
            }
        }
        // "Listen" (sound without the screen) on a phone without direct access: Android lets
        // apps record what the phone plays only during a screen-share, so ask for one (with
        // auto-consent it starts by itself; otherwise the phone shows its "Start now" prompt).
        // The viewer waits up to 45 s for this answer.
        if (Projection.mp == null && hello.optBoolean("ask") && Build.VERSION.SDK_INT >= 29 &&
            AudioStream.supported() && granted(Manifest.permission.RECORD_AUDIO)
        ) {
            Projection.requestConsent(app, hello.optString("peer", "Your device"))
            val t0 = System.currentTimeMillis()
            while (Projection.mp == null && !Projection.denied && System.currentTimeMillis() - t0 < 40_000) {
                Thread.sleep(150)
                if (sock.isClosed) return
            }
        }
        val mp = Projection.mp
        val why = when {
            Build.VERSION.SDK_INT < 29 || !AudioStream.supported() -> "audio_unsupported"
            !granted(Manifest.permission.RECORD_AUDIO) -> "audio_no_permission"
            mp == null && hello.optBoolean("ask") -> if (Projection.denied) "audio_denied" else "audio_no_answer"
            mp == null -> if (Build.VERSION.SDK_INT >= 30) "audio_needs_direct" else "audio_needs_screen"
            else -> null
        }
        val rec = if (why == null && Build.VERSION.SDK_INT >= 29) try {
            playbackRecorder(mp!!)
        } catch (_: Exception) {
            null
        } else null
        if (rec == null) {
            writeLine(out, "ERR ${why ?: "audio_unavailable"}")
            sock.close()
            return
        }
        writeLine(out, "OK " + JSONObject().put("ch", "audio").put("codec", "opus").put("source", "playback"))
        Projection.users(+1)
        try {
            AudioStream(out, input, rec, "playback", hello).run()
        } finally {
            Projection.users(-1)
        }
    }

    @android.annotation.SuppressLint("MissingPermission")
    @androidx.annotation.RequiresApi(29)
    private fun playbackRecorder(mp: android.media.projection.MediaProjection): AudioRecord {
        val cfg = AudioPlaybackCaptureConfiguration.Builder(mp)
            .addMatchingUsage(AudioAttributes.USAGE_MEDIA)
            .addMatchingUsage(AudioAttributes.USAGE_GAME)
            .addMatchingUsage(AudioAttributes.USAGE_UNKNOWN)
            .build()
        val mask = AudioFormat.CHANNEL_IN_STEREO
        val min = AudioRecord.getMinBufferSize(AudioStream.RATE, mask, AudioFormat.ENCODING_PCM_16BIT)
        val r = AudioRecord.Builder()
            .setAudioFormat(AudioFormat.Builder().setEncoding(AudioFormat.ENCODING_PCM_16BIT)
                .setSampleRate(AudioStream.RATE).setChannelMask(mask).build())
            .setBufferSizeInBytes(maxOf(min, 3840) * 4)
            .setAudioPlaybackCaptureConfig(cfg)
            .build()
        if (r.state != AudioRecord.STATE_INITIALIZED) {
            r.release()
            throw IllegalStateException("playback capture unavailable")
        }
        return r
    }

    /** A recorder of the microphone (finding a lost phone). */
    @android.annotation.SuppressLint("MissingPermission")
    fun micRecorder(): AudioRecord {
        val min = AudioRecord.getMinBufferSize(AudioStream.RATE, AudioFormat.CHANNEL_IN_MONO, AudioFormat.ENCODING_PCM_16BIT)
        @Suppress("DEPRECATION")
        val r = AudioRecord(MediaRecorder.AudioSource.MIC, AudioStream.RATE, AudioFormat.CHANNEL_IN_MONO,
            AudioFormat.ENCODING_PCM_16BIT, maxOf(min, 1920) * 4)
        if (r.state != AudioRecord.STATE_INITIALIZED) {
            r.release()
            throw IllegalStateException("microphone unavailable")
        }
        return r
    }

    // ============================================================== control ==

    /**
     * The helper's control channel, reopened when it drops (the helper
     * restarts itself after an app update) - input keeps working instead of
     * the whole session closing.
     */
    private class HelperInput(
        private val hello: JSONObject,
        private val onLine: (String) -> Unit,
        private val onChange: () -> Unit,
    ) {
        @Volatile private var link: Pair<Socket, String>? = null
        @Volatile var denied = false
            private set
        @Volatile private var closed = false
        private var lastTry = 0L

        val up get() = link != null && !denied

        /**
         * Connects to the helper; its `OK ...` line, or null when it isn't running. A helper
         * that ought to run is started again: right away when [wait] (a session starting),
         * otherwise in the background, for the next try (input mustn't stall meanwhile).
         */
        fun open(wait: Boolean = false): String? {
            lastTry = android.os.SystemClock.uptimeMillis()
            val l = ShellLink.open(app, "control", hello)
                ?: (if (wait && ShellLink.revive(app)) ShellLink.open(app, "control", hello) else null)
            if (l == null) {
                if (!wait) thread(isDaemon = true) { ShellLink.revive(app) }
                return null
            }
            link = l
            denied = try {
                !JSONObject(l.second.substringAfter(' ', "{}")).optBoolean("inject", true)
            } catch (_: Exception) {
                false
            }
            thread(name = "direct-ctl", isDaemon = true) { read(l) }
            return l.second
        }

        private fun read(l: Pair<Socket, String>) {
            try {
                val hin = l.first.getInputStream()
                while (true) {
                    val line = VideoStream.readLine(hin)
                    if (line.startsWith("ERR inject_denied")) {
                        denied = true
                        onChange()
                    } else {
                        onLine(line)
                    }
                }
            } catch (_: Exception) {
            }
            if (link === l && !closed) {
                link = null
                onChange()
            }
        }

        /**
         * Sends one input line. A helper that went away (it restarts itself
         * after an app update) is reconnected, at most every 2 s; false means
         * this line needs the fallback.
         */
        fun send(line: String): Boolean {
            if (denied || closed) return false
            var l = link
            if (l == null) {
                if (android.os.SystemClock.uptimeMillis() - lastTry < 2000 || open() == null) return false
                l = link ?: return false
                onChange()
                if (denied) return false
            }
            return try {
                val o = l.first.getOutputStream()
                synchronized(o) {
                    o.write("$line\n".toByteArray())
                    o.flush()
                }
                true
            } catch (_: IOException) {
                try { l.first.close() } catch (_: Exception) {}
                if (link === l) {
                    link = null
                    onChange()
                }
                false
            }
        }

        fun close() {
            closed = true
            try { link?.first?.close() } catch (_: Exception) {}
            link = null
        }
    }

    private fun control(sock: Socket, input: InputStream, out: OutputStream, hello: JSONObject) {
        val allowInput = hello.optBoolean("allow_input", true)
        val dex = hello.optString("display") == "dex"
        if (dex && (!allowInput || ShellLink.ensure(app) == null)) {
            // input for the desktop display goes through the helper only (the phone's own
            // input service would touch the phone's screen instead)
            writeLine(out, if (allowInput) "ERR dex_needs_direct" else "ERR control_disabled")
            sock.close()
            return
        }
        val lock = Any()
        var reported = ""
        var helper: HelperInput? = null
        // Tell the viewer how input works here, so "touches do nothing" always has a reason on screen.
        fun mode() = when {
            !allowInput -> "off"
            helper?.up == true -> "direct"
            InputService.instance != null -> "accessibility"
            else -> "none"
        }
        fun report() {
            synchronized(lock) {
                val now = mode()
                if (now == reported) return
                reported = now
                val running = if (now == "direct") JSONObject() else ShellLink.ping(app)
                try {
                    writeLine(out, "INFO " + about(running).put("input", now).put("inject_denied", helper?.denied == true))
                } catch (_: Exception) {
                }
            }
        }
        if (allowInput) {
            helper = HelperInput(hello, { l -> try { writeLine(out, l) } catch (_: Exception) {} }) {
                thread(isDaemon = true) { report() }
            }
        }
        val helperOk = helper?.open(wait = true)
        synchronized(lock) { reported = mode() }
        val ok = if (helperOk != null && helper?.up == true) {
            okWith(helperOk, about(JSONObject()).put("input", "direct"))
        } else {
            "OK " + info("control", if (helperOk != null) JSONObject() else null).put("input", reported)
                .put("inject_denied", helper?.denied == true)
        }
        writeLine(out, ok)
        val local = LocalControl(allowInput)
        // Trackpad only: no picture session holds the locks, and over Wi-Fi in its power-save
        // naps the pointer's moves came in clumps (50-300 ms apart) - it jerked along.
        val trackpad = hello.optBoolean("trackpad", false)
        if (trackpad) SessionLocks.acquire(app)
        try {
            while (true) {
                val line = VideoStream.readLine(input)
                if (line.isEmpty()) continue
                val cmd = line.substringBefore(':').uppercase()
                val h = helper
                when {
                    cmd == "PING" -> writeLine(out, "PONG:" + line.substringAfter(':', ""))
                    cmd == "CLIP" -> local.handle(line)
                    // "find my phone" isn't control: it works with control turned off too
                    cmd == "RING" -> ring(line.substringAfter(':', "").trim() != "off")
                    !allowInput -> {}
                    h != null && direct(h, line, cmd) -> {}
                    // the desktop display's input is the helper's alone (the fallback would touch this screen)
                    dex -> {}
                    else -> {
                        report()
                        local.handle(line)
                    }
                }
            }
        } catch (_: Exception) {
        } finally {
            if (trackpad) SessionLocks.release()
            InputService.instance?.cancelTouch()
            helper?.close()
            try { sock.close() } catch (_: Exception) {}
        }
    }

    /** One input line through the helper; false when it's gone (the caller falls back). */
    private fun direct(h: HelperInput, line: String, cmd: String): Boolean {
        if (cmd == "TYPE" && !typeable(line.substringAfter(':', ""))) {
            // characters the key map can't type (emoji, other scripts): paste them; the
            // fallback types them itself, so the clipboard is only touched when the helper is there
            if (!h.up) return false
            setClipboard(line.substringAfter(':', ""))
            Thread.sleep(40)
            return h.send("KEY:paste")
        }
        return h.send(line)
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
    fun ring(on: Boolean) {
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
