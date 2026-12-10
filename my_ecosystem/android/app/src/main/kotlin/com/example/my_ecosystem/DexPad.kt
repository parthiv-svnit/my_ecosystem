package com.example.my_ecosystem

import android.content.Context
import org.json.JSONObject
import java.net.Socket
import java.util.concurrent.Executors
import kotlin.concurrent.thread

/**
 * This phone as the trackpad of its desktop display (DeX) that a PC shows - like Samsung
 * DeX's own touchpad. The pad's lines go to the direct-access helper's control channel for
 * that display (see ShellMain.Control, `dex`); the PC draws the pointer where it went.
 */
object DexPad {
    @Volatile private var link: Socket? = null
    private val io = Executors.newSingleThreadExecutor { r -> Thread(r, "dex-pad").apply { isDaemon = true } }

    /** Connects the pad (on a worker thread); [done] gets null, or why it can't. */
    fun open(ctx: Context, done: (String?) -> Unit) {
        io.execute {
            closeNow()
            val l = ShellLink.open(ctx, "control", JSONObject().put("display", "dex").put("trackpad", true))
            if (l == null) {
                done("no_direct")
                return@execute
            }
            link = l.first
            // the helper's lines (pointer positions for the PC) aren't for the pad
            thread(name = "dex-pad-in", isDaemon = true) {
                try {
                    val input = l.first.getInputStream()
                    val buf = ByteArray(4096)
                    while (input.read(buf) >= 0) { /* drain */ }
                } catch (_: Exception) {
                }
                if (link === l.first) {
                    link = null
                    EcosystemPlugin.emit(mapOf("event" to "dex_pad", "closed" to true))
                }
            }
            done(null)
        }
    }

    fun send(line: String) {
        io.execute {
            val s = link ?: return@execute
            try {
                val o = s.getOutputStream()
                o.write("$line\n".toByteArray())
                o.flush()
            } catch (_: Exception) {
                closeNow()
            }
        }
    }

    fun close() = io.execute { closeNow() }

    private fun closeNow() {
        val s = link ?: return
        link = null
        try {
            // let go of anything held (a drag) before the helper notices the link is gone
            s.getOutputStream().write("RELEASE\n".toByteArray())
        } catch (_: Exception) {
        }
        try {
            s.close()
        } catch (_: Exception) {
        }
    }
}
