package com.example.my_ecosystem

import android.graphics.PixelFormat
import android.hardware.HardwareBuffer
import android.media.ImageReader
import android.os.Build
import android.os.Handler
import android.os.HandlerThread
import android.view.Surface
import kotlin.math.roundToInt

/**
 * A desktop of its own on the phone, shown on a PC: a virtual display made the
 * way scrcpy's `--new-display` makes one (what the user's Dex.bat used). It is
 * trusted, keeps its own focus and shows system decorations, so Android puts a
 * home screen and task bar on it - and on Samsung One UI 8 or newer, the full
 * Samsung DeX desktop. The phone's own screen stays free meanwhile.
 *
 * Runs in the direct-access helper (the shell user may make such displays). One
 * at a time, shared by the PC window that shows it ([DexCapture]) and whatever
 * controls it; it stays for [GRACE_MS] after the last one leaves, so a short
 * reconnect doesn't close the apps open on it (they close with the display).
 */
object DexDisplay {
    // DisplayManager.VIRTUAL_DISPLAY_FLAG_*
    private const val PUBLIC = 1 shl 0
    private const val PRESENTATION = 1 shl 1
    private const val OWN_CONTENT_ONLY = 1 shl 3
    private const val SUPPORTS_TOUCH = 1 shl 6
    private const val ROTATES_WITH_CONTENT = 1 shl 7
    private const val DESTROY_CONTENT_ON_REMOVAL = 1 shl 8
    private const val SHOULD_SHOW_SYSTEM_DECORATIONS = 1 shl 9
    private const val TRUSTED = 1 shl 10
    private const val OWN_DISPLAY_GROUP = 1 shl 11
    private const val ALWAYS_UNLOCKED = 1 shl 12
    private const val TOUCH_FEEDBACK_DISABLED = 1 shl 13
    private const val OWN_FOCUS = 1 shl 14
    private const val DEVICE_DISPLAY_GROUP = 1 shl 15

    private const val GRACE_MS = 15_000L

    /** Its display id, or -1 while there is none. */
    @Volatile var id = -1
        private set
    @Volatile var width = 0
        private set
    @Volatile var height = 0
        private set
    @Volatile var dpi = 0
        private set

    private val lock = Object()
    private var dm: Any? = null
    private var cb: Any? = null
    private var users = 0
    private var generation = 0

    /**
     * The size for a [w] x [h] screen (a PC monitor): rounded to what video encoders take,
     * with Dex.bat's density (about 160 at 1080p, 213 at 1440p, 320 at 4K) unless [dpi] is given.
     */
    fun sizeFor(w: Int, h: Int, dpi: Int): Triple<Int, Int, Int> {
        val cw = (w.coerceIn(640, 3840) / 16) * 16
        val ch = (h.coerceIn(480, 2160) / 16) * 16
        val d = if (dpi in 80..640) dpi else (ch * 4 / 27.0).roundToInt().coerceIn(120, 480)
        return Triple(cw, ch, d)
    }

    /** Uses the display (making it, or resizing it to [w] x [h] at [dpi]); its id, or -1. */
    fun acquire(w: Int, h: Int, dpi: Int): Int = synchronized(lock) {
        users++
        generation++
        try {
            if (id >= 0) {
                if (w != width || h != height || dpi != this.dpi) resize(w, h, dpi)
            } else {
                create(w, h, dpi)
            }
        } catch (e: Throwable) {
            ShellMain.log("dex display: ${(e as? java.lang.reflect.InvocationTargetException)?.targetException ?: e}")
            users--
            return -1
        }
        id
    }

    /** One user less; the last one closes it after a grace period. */
    fun release() {
        synchronized(lock) {
            users = (users - 1).coerceAtLeast(0)
            if (users > 0) return
            val g = ++generation
            Thread({
                Thread.sleep(GRACE_MS)
                synchronized(lock) {
                    if (users == 0 && generation == g) destroy()
                }
            }, "dex-close").apply { isDaemon = true }.start()
        }
    }

    /** Where the display draws ([s] null: nowhere, while no PC shows it). */
    fun setSurface(s: Surface?) {
        synchronized(lock) {
            val m = dm ?: return
            try {
                m.javaClass.methods.first { it.name == "setVirtualDisplaySurface" }.invoke(m, cb, s)
            } catch (e: Exception) {
                ShellMain.log("dex surface: $e")
            }
        }
    }

    private fun flags(): Int {
        var f = PUBLIC or PRESENTATION or OWN_CONTENT_ONLY or SUPPORTS_TOUCH or ROTATES_WITH_CONTENT or
            DESTROY_CONTENT_ON_REMOVAL or SHOULD_SHOW_SYSTEM_DECORATIONS
        if (Build.VERSION.SDK_INT >= 33) f = f or TRUSTED or OWN_DISPLAY_GROUP or ALWAYS_UNLOCKED or TOUCH_FEEDBACK_DISABLED
        if (Build.VERSION.SDK_INT >= 34) f = f or OWN_FOCUS or DEVICE_DISPLAY_GROUP
        return f
    }

    private fun create(w: Int, h: Int, d: Int) {
        val mgr = Svc.get("display", "android.hardware.display.IDisplayManager")
            ?: throw IllegalStateException("no display service")
        val bc = Class.forName("android.hardware.display.VirtualDisplayConfig\$Builder")
        val b = bc.getConstructor(String::class.java, Int::class.javaPrimitiveType, Int::class.javaPrimitiveType, Int::class.javaPrimitiveType)
            .newInstance("Ecosystem desktop", w, h, d)
        bc.getMethod("setFlags", Int::class.javaPrimitiveType).invoke(b, flags())
        val config = bc.getMethod("build").invoke(b)
        val cbc = Class.forName("android.hardware.display.DisplayManagerGlobal\$VirtualDisplayCallback")
        val ctor = cbc.declaredConstructors.first { it.parameterTypes.size == 2 }
        ctor.isAccessible = true
        val callback = ctor.newInstance(null, null)
        val make = mgr.javaClass.methods.first { it.name == "createVirtualDisplay" && it.parameterTypes.size == 4 }
        val newId = make.invoke(mgr, config, callback, null, "com.android.shell") as Int
        if (newId < 0) throw IllegalStateException("display id $newId")
        dm = mgr
        cb = callback
        id = newId
        width = w
        height = h
        dpi = d
        cursorX = w / 2f
        cursorY = h / 2f
        ShellMain.log("dex display $newId ${w}x$h/$d")
    }

    private fun resize(w: Int, h: Int, d: Int) {
        val m = dm ?: return
        m.javaClass.methods.first { it.name == "resizeVirtualDisplay" }.invoke(m, cb, w, h, d)
        width = w
        height = h
        dpi = d
        cursorX = cursorX.coerceIn(0f, w - 1f)
        cursorY = cursorY.coerceIn(0f, h - 1f)
    }

    private fun destroy() {
        val m = dm
        if (m != null && cb != null) {
            try {
                m.javaClass.methods.first { it.name == "releaseVirtualDisplay" }.invoke(m, cb)
            } catch (_: Exception) {
            }
        }
        ShellMain.log("dex display $id closed")
        dm = null
        cb = null
        id = -1
    }

    // ------------------------------------------------- the trackpad's pointer --

    /** Where a trackpad's pointer is on the display (it moves by relative steps). */
    @Volatile var cursorX = 0f
    @Volatile var cursorY = 0f

    /** Control sessions to tell when another one moved that pointer (a PC draws it). */
    val watchers = java.util.concurrent.CopyOnWriteArrayList<(ShellMain.Control, Float, Float) -> Unit>()

    /** Moves that pointer by ([dx], [dy]) and says where it is now. */
    fun moveCursor(dx: Float, dy: Float): Pair<Float, Float> {
        cursorX = (cursorX + dx).coerceIn(0f, (width - 1).coerceAtLeast(0).toFloat())
        cursorY = (cursorY + dy).coerceIn(0f, (height - 1).coerceAtLeast(0).toFloat())
        return Pair(cursorX, cursorY)
    }
}

/**
 * The desktop display as a [CaptureSource]: what the PC's DeX window shows.
 *
 * Its [refresh] never takes the display's surface away, as the mirrors' refresh does: to
 * Android a desktop without a surface is a screen turned off, so every app on it paused and
 * came back each time the stream caught up with its link - that was DeX flickering.
 */
class DexCapture(private val w: Int, private val h: Int, private val dpi: Int) : CaptureSource {
    private val lock = Any()
    private var acquired = false
    private var surface: Surface? = null
    @Volatile private var stream: VideoStream? = null
    private var spare: ImageReader? = null // what the desktop redraws itself into (see redraw)
    private var back: Runnable? = null // puts the encoder's surface back

    override fun displaySize() = Triple(w, h, dpi)

    override fun prepare(stream: VideoStream): Boolean {
        this.stream = stream
        acquired = DexDisplay.acquire(w, h, dpi) >= 0
        if (!acquired) {
            stream.status("dex_failed")
            Thread.sleep(500)
        }
        return acquired
    }

    override fun attach(surface: Surface, w: Int, h: Int, dpi: Int): Boolean {
        if (!acquired) return false
        synchronized(lock) {
            cancelBack()
            this.surface = surface
            DexDisplay.setSurface(surface)
        }
        return true
    }

    override fun detach(surface: Surface) {
        synchronized(lock) {
            if (this.surface != surface) return
            cancelBack()
            DexDisplay.setSurface(null)
            this.surface = null
        }
    }

    /**
     * After skipped frames: the PC gets what the desktop shows now. If frames come by
     * themselves the picture is moving, and the newest is on its way anyway. If not (one
     * frame alone may be the encoder repeating the old one), the desktop draws itself into
     * a spare surface and then whole into the encoder's again: swapped, never taken away,
     * so the desktop stays on.
     */
    override fun refresh() {
        val st = stream ?: return
        val from = st.framesSent
        Redraw.handler.postDelayed({ if (st.framesSent - from < 2) redraw() }, 150)
    }

    private fun redraw() {
        synchronized(lock) {
            if (surface == null || back != null) return
            val r = spare ?: makeSpare() ?: return
            DexDisplay.setSurface(r.surface)
            val b = Runnable { swapBack() }
            back = b
            Redraw.handler.postDelayed(b, 300) // if no frame comes to the spare, back anyway
        }
    }

    private fun makeSpare(): ImageReader? = try {
        val r = if (Build.VERSION.SDK_INT >= 29) {
            ImageReader.newInstance(w, h, PixelFormat.RGBA_8888, 2, HardwareBuffer.USAGE_GPU_COLOR_OUTPUT)
        } else {
            ImageReader.newInstance(w, h, PixelFormat.RGBA_8888, 2)
        }
        // a frame there is only the cue to go back
        r.setOnImageAvailableListener({ rr ->
            try {
                rr.acquireLatestImage()?.close()
            } catch (_: Exception) {
            }
            swapBack()
        }, Redraw.handler)
        spare = r
        r
    } catch (e: Exception) {
        ShellMain.log("dex redraw: $e")
        null
    }

    private fun swapBack() {
        synchronized(lock) {
            val b = back ?: return
            back = null
            Redraw.handler.removeCallbacks(b)
            surface?.let { DexDisplay.setSurface(it) }
        }
    }

    private fun cancelBack() {
        back?.let { Redraw.handler.removeCallbacks(it) }
        back = null
    }

    override val alive get() = DexDisplay.id >= 0

    /** The stream ended. */
    fun close() {
        if (!acquired) return
        acquired = false
        synchronized(lock) { surface }?.let { detach(it) }
        stream = null
        val r = synchronized(lock) { spare.also { spare = null } }
        // on its own thread, where its listener runs
        if (r != null) Redraw.handler.post {
            try {
                r.close()
            } catch (_: Exception) {
            }
        }
        DexDisplay.release()
    }

    /** One thread for every capture's redraws, and the spare surfaces' frames. */
    private object Redraw {
        val handler: Handler by lazy { Handler(HandlerThread("dex-redraw").apply { isDaemon = true; start() }.looper) }
    }
}
