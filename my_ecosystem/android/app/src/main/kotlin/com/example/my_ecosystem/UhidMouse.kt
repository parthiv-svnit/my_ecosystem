package com.example.my_ecosystem

import android.system.Os
import android.system.OsConstants
import java.io.FileDescriptor
import java.nio.ByteBuffer
import java.nio.ByteOrder
import kotlin.math.roundToInt

/**
 * A virtual USB mouse, through the Linux UHID driver (`/dev/uhid`, open to the
 * shell user through its `uhid` group - so this runs in the direct-access helper
 * only). To Android it is a real mouse: it shows its pointer, moves it with its
 * own pointer speed and acceleration, and takes clicks and wheel turns at the
 * pointer - what the trackpad mode needs, where nothing on the phone's screen is
 * seen from the other device.
 *
 * Shared by the control sessions that use it ([acquire] / [release]); the device
 * goes away when the last one ends, and its pointer with it.
 */
object UhidMouse {
    private const val UHID_DESTROY = 1
    private const val UHID_CREATE2 = 11
    private const val UHID_INPUT2 = 12
    private const val BUS_VIRTUAL = 0x06

    /** 5 buttons, X / Y / wheel (relative, -127..127), then AC Pan (horizontal wheel). */
    private val DESCRIPTOR = byteArrayOf(
        0x05, 0x01, // Usage Page (Generic Desktop)
        0x09, 0x02, // Usage (Mouse)
        0xA1.toByte(), 0x01, // Collection (Application)
        0x09, 0x01, //   Usage (Pointer)
        0xA1.toByte(), 0x00, //   Collection (Physical)
        0x05, 0x09, //     Usage Page (Buttons)
        0x19, 0x01, //     Usage Minimum (1)
        0x29, 0x05, //     Usage Maximum (5)
        0x15, 0x00, //     Logical Minimum (0)
        0x25, 0x01, //     Logical Maximum (1)
        0x95.toByte(), 0x05, //     Report Count (5)
        0x75, 0x01, //     Report Size (1)
        0x81.toByte(), 0x02, //     Input (Data, Variable, Absolute)
        0x95.toByte(), 0x01, //     Report Count (1)
        0x75, 0x03, //     Report Size (3)
        0x81.toByte(), 0x01, //     Input (Constant): padding
        0x05, 0x01, //     Usage Page (Generic Desktop)
        0x09, 0x30, //     Usage (X)
        0x09, 0x31, //     Usage (Y)
        0x09, 0x38, //     Usage (Wheel)
        0x15, 0x81.toByte(), //     Logical Minimum (-127)
        0x25, 0x7F, //     Logical Maximum (127)
        0x75, 0x08, //     Report Size (8)
        0x95.toByte(), 0x03, //     Report Count (3)
        0x81.toByte(), 0x06, //     Input (Data, Variable, Relative)
        0x05, 0x0C, //     Usage Page (Consumer)
        0x0A, 0x38, 0x02, //     Usage (AC Pan)
        0x15, 0x81.toByte(), //     Logical Minimum (-127)
        0x25, 0x7F, //     Logical Maximum (127)
        0x75, 0x08, //     Report Size (8)
        0x95.toByte(), 0x01, //     Report Count (1)
        0x81.toByte(), 0x06, //     Input (Data, Variable, Relative)
        0xC0.toByte(), //   End Collection
        0xC0.toByte(), // End Collection
    )

    private val lock = Any()
    private var fd: FileDescriptor? = null
    private var users = 0
    private var buttons = 0
    // fractions carried over, so slow moves and small scrolls still add up
    private var restX = 0f
    private var restY = 0f
    private var restWheel = 0f
    private var restPan = 0f

    /** A session starts using the mouse; false if this phone has no UHID. */
    fun acquire(): Boolean = synchronized(lock) {
        if (fd == null && !create()) return false
        users++
        true
    }

    /** ... and stops: buttons it held are let go, and the last one removes the mouse. */
    fun release() = synchronized(lock) {
        if (users == 0) return
        users--
        if (buttons != 0) {
            buttons = 0
            send(0, 0, 0, 0)
        }
        if (users == 0) destroy()
    }

    val available: Boolean get() = synchronized(lock) { fd != null }

    /** Moves the pointer by ([dx], [dy]) mouse counts (Android then applies its pointer speed). */
    fun move(dx: Float, dy: Float) = synchronized(lock) {
        restX += dx
        restY += dy
        var x = restX.toInt()
        var y = restY.toInt()
        restX -= x
        restY -= y
        // a report carries -127..127 per axis: a long move goes out in steps
        while (x != 0 || y != 0) {
            val sx = x.coerceIn(-127, 127)
            val sy = y.coerceIn(-127, 127)
            send(sx, sy, 0, 0)
            x -= sx
            y -= sy
        }
    }

    /** [notches] > 0 scrolls up; [pan] > 0 scrolls right. Fractions add up across calls. */
    fun wheel(notches: Float, pan: Float) = synchronized(lock) {
        restWheel += notches
        restPan += pan
        val w = restWheel.roundToInt().coerceIn(-127, 127)
        val p = restPan.roundToInt().coerceIn(-127, 127)
        restWheel -= w
        restPan -= p
        if (w != 0 || p != 0) send(0, 0, w, p)
    }

    fun button(name: String, down: Boolean) = synchronized(lock) {
        val bit = bit(name)
        buttons = if (down) buttons or bit else buttons and bit.inv()
        send(0, 0, 0, 0)
    }

    /** Lets go of every button held. */
    fun letGo() = synchronized(lock) {
        if (buttons == 0) return
        buttons = 0
        send(0, 0, 0, 0)
    }

    fun click(name: String) {
        button(name, true)
        button(name, false)
    }

    private fun bit(name: String) = when (name) {
        "right" -> 2
        "middle" -> 4
        "back", "x1" -> 8
        "forward", "x2" -> 16
        else -> 1
    }

    // ------------------------------------------------------------------ uhid --

    private fun create(): Boolean {
        return try {
            val f = Os.open("/dev/uhid", OsConstants.O_RDWR, 0)
            val name = "Ecosystem trackpad".toByteArray(Charsets.UTF_8)
            val b = ByteBuffer.allocate(280 + DESCRIPTOR.size).order(ByteOrder.nativeOrder())
            b.putInt(UHID_CREATE2)
            b.put(name, 0, minOf(name.size, 127))
            b.position(4 + 128 + 64 + 64)
            b.putShort(DESCRIPTOR.size.toShort())
            b.putShort(BUS_VIRTUAL.toShort())
            b.putInt(0) // vendor
            b.putInt(0) // product
            b.putInt(0) // version
            b.putInt(0) // country
            b.put(DESCRIPTOR)
            write(f, b.array())
            fd = f
            buttons = 0
            restX = 0f; restY = 0f; restWheel = 0f; restPan = 0f
            // The driver queues what happens to the device (start, open, ...); read it so the
            // queue never fills. Ends when the device is closed.
            Thread({
                val buf = ByteArray(4380)
                try {
                    while (true) if (Os.read(f, buf, 0, buf.size) <= 0) break
                } catch (_: Exception) {
                }
            }, "uhid-events").apply { isDaemon = true }.start()
            true
        } catch (_: Exception) {
            false
        }
    }

    private fun destroy() {
        val f = fd ?: return
        fd = null
        try {
            write(f, ByteBuffer.allocate(4).order(ByteOrder.nativeOrder()).putInt(UHID_DESTROY).array())
        } catch (_: Exception) {
        }
        try {
            Os.close(f)
        } catch (_: Exception) {
        }
    }

    private fun send(dx: Int, dy: Int, wheel: Int, pan: Int) {
        val f = fd ?: return
        val b = ByteBuffer.allocate(4 + 2 + 5).order(ByteOrder.nativeOrder())
        b.putInt(UHID_INPUT2)
        b.putShort(5)
        b.put(buttons.toByte())
        b.put(dx.toByte())
        b.put(dy.toByte())
        b.put(wheel.toByte())
        b.put(pan.toByte())
        try {
            write(f, b.array())
        } catch (_: Exception) {
            // the device is gone (the driver closed it): make it again on next use
            destroy()
            if (users > 0) create()
        }
    }

    private fun write(f: FileDescriptor, bytes: ByteArray) {
        var off = 0
        while (off < bytes.size) off += Os.write(f, bytes, off, bytes.size - off)
    }
}
