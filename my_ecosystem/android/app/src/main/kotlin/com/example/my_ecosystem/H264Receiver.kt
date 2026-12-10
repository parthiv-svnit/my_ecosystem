package com.example.my_ecosystem

import android.media.MediaCodec
import android.media.MediaFormat
import android.os.Build
import android.os.Handler
import android.os.HandlerThread
import android.os.SystemClock
import io.flutter.view.TextureRegistry
import org.json.JSONObject
import java.io.BufferedInputStream
import java.io.ByteArrayOutputStream
import java.io.DataInputStream
import java.io.IOException
import java.io.OutputStream
import java.net.InetSocketAddress
import java.net.Socket
import java.nio.ByteBuffer
import java.util.concurrent.LinkedBlockingQueue
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicInteger
import kotlin.concurrent.thread

/**
 * Receives the host's H.264 stream on its own socket and decodes it with the
 * phone's hardware decoder (MediaCodec) straight into a Flutter texture.
 * Frames never pass through Dart, so there is no copy or decode on the UI side.
 *
 * Wire format (after the HELLO/OK handshake): [type u8][len u32 BE][payload]
 *   type 0 = JSON config {"width","height",...}, type 4 = one Annex-B access unit.
 */
class H264Receiver(
    private val producer: TextureRegistry.SurfaceProducer,
    private val host: String,
    private val port: Int,
    private val hello: String,
    private val emit: (Map<String, Any?>) -> Unit,
) {
    companion object {
        private const val MIME = "video/avc"
        private const val PKT_CONFIG = 0
        private const val PKT_H264 = 4
    }

    @Volatile private var running = false
    @Volatile private var surfaceValid = true
    @Volatile private var codecBroken = false
    @Volatile private var socket: Socket? = null
    private var out: OutputStream? = null
    private val outLock = Any()
    private val codecLock = Any()
    private var codec: MediaCodec? = null
    private var codecThread: HandlerThread? = null
    private val inputSlots = LinkedBlockingQueue<Int>()
    private var width = 0
    private var height = 0
    private var lastKeyRequest = 0L
    private val rendered = AtomicInteger(0)
    private var frames = 0L // access units received: acknowledged to the host for its flow control
    private var wifi: android.net.wifi.WifiManager.WifiLock? = null
    var appContext: android.content.Context? = null

    fun start() {
        running = true
        appContext?.let { wifi = SessionLocks.lowLatencyWifi(it, "ecosystem:viewer") }
        producer.setCallback(object : TextureRegistry.SurfaceProducer.Callback {
            override fun onSurfaceAvailable() {
                surfaceValid = true
                requestKeyframe(force = true)
            }

            override fun onSurfaceCleanup() {
                surfaceValid = false
                synchronized(codecLock) { releaseDecoderLocked() }
            }
        })
        thread(name = "ecosystem-h264", isDaemon = true) { readLoop() }
    }

    fun stop() {
        running = false
        try { wifi?.release() } catch (_: Exception) {}
        wifi = null
        try { socket?.close() } catch (_: IOException) {}
        synchronized(codecLock) { releaseDecoderLocked() }
        producer.release()
    }

    /** A control line on the video channel (e.g. `SET {...}` to change quality live). */
    fun sendLine(line: String) {
        thread(isDaemon = true) {
            synchronized(outLock) {
                try { out?.apply { write((line.trimEnd() + "\n").toByteArray(Charsets.UTF_8)); flush() } } catch (_: IOException) {}
            }
        }
    }

    /** Tells the host this frame arrived: it keeps only a few frames in flight (no lag build-up). */
    private fun ack(n: Long) {
        synchronized(outLock) {
            try {
                out?.write(("ACK " + n + "\n").toByteArray())
                out?.flush()
            } catch (_: IOException) {
            }
        }
    }

    private fun hasSps(buf: ByteArray, len: Int): Boolean {
        // SPS sits at the start of keyframes; look at the first few NAL headers only.
        var i = 0
        var seen = 0
        while (i + 3 < len && seen < 4) {
            if (buf[i].toInt() == 0 && buf[i + 1].toInt() == 0 && buf[i + 2].toInt() == 1) {
                if ((buf[i + 3].toInt() and 0x1f) == 7) return true
                seen++
                i += 3
            } else {
                i++
            }
            if (i > 256 && seen == 0) return false
        }
        return false
    }

    fun requestKeyframe(force: Boolean = false) {
        val now = SystemClock.elapsedRealtime()
        if (!force && now - lastKeyRequest < 300) return
        lastKeyRequest = now
        thread(isDaemon = true) {
            synchronized(outLock) {
                try { out?.apply { write("KEYFRAME\n".toByteArray()); flush() } } catch (_: IOException) {}
            }
        }
    }

    // ------------------------------------------------------------ network --

    private fun readLine(input: DataInputStream): String {
        val bytes = ByteArrayOutputStream()
        while (bytes.size() < 16384) {
            val b = input.read()
            if (b < 0) throw IOException("closed during handshake")
            if (b == '\n'.code) break
            bytes.write(b)
        }
        return bytes.toString("UTF-8").trimEnd('\r')
    }

    private fun readLoop() {
        var closedByError = false
        // Published before connecting, so stop() can close it at any moment: a receiver
        // stopped while it was still connecting used to stay connected (unread) and leave
        // the host streaming into it, a second stream next to the new one.
        val s = Socket()
        socket = s
        try {
            if (!running) return
            s.tcpNoDelay = true
            s.receiveBufferSize = 1 shl 20
            s.connect(InetSocketAddress(host, port), 5000)
            synchronized(outLock) {
                out = s.getOutputStream()
                out!!.write("HELLO $hello\n".toByteArray(Charsets.UTF_8))
                out!!.flush()
            }
            val input = DataInputStream(BufferedInputStream(s.getInputStream(), 1 shl 16))
            val line = readLine(input)
            if (!running) return
            if (!line.startsWith("OK ")) {
                emit(mapOf("event" to "error", "message" to line.ifEmpty { "handshake failed" }))
                return
            }
            emit(mapOf("event" to "hello", "info" to line.substring(3)))

            var buf = ByteArray(1 shl 20)
            var statStart = SystemClock.elapsedRealtime()
            var bytes = 0L
            var packets = 0
            while (running) {
                val type = input.readUnsignedByte()
                val len = input.readInt()
                if (len < 0 || len > (64 shl 20)) throw IOException("bad packet length $len")
                if (len > buf.size) buf = ByteArray(len + (len shr 1))
                input.readFully(buf, 0, len)
                when (type) {
                    PKT_CONFIG -> handleConfig(String(buf, 0, len, Charsets.UTF_8))
                    PKT_H264 -> {
                        // Make the decoder show every frame immediately (see Sps).
                        val fixed = if (hasSps(buf, len)) Sps.patchAccessUnit(buf, len) else null
                        if (fixed != null) feed(fixed, fixed.size) else feed(buf, len)
                        packets++
                        bytes += len
                        frames++
                        ack(frames)
                    }
                }
                val now = SystemClock.elapsedRealtime()
                if (now - statStart >= 1000) {
                    val secs = (now - statStart) / 1000.0
                    emit(mapOf(
                        "event" to "stats",
                        "fps" to rendered.getAndSet(0) / secs,
                        "rx_fps" to packets / secs,
                        "kbps" to bytes * 8 / 1000.0 / secs,
                    ))
                    statStart = now; bytes = 0; packets = 0
                }
            }
        } catch (e: Exception) {
            closedByError = running
            if (running) emit(mapOf("event" to "error", "message" to (e.message ?: e.toString())))
        } finally {
            try { s.close() } catch (_: IOException) {}
            if (running) emit(mapOf("event" to "closed", "error" to closedByError))
        }
    }

    private fun handleConfig(json: String) {
        val o = JSONObject(json)
        val ev = mutableMapOf<String, Any?>("event" to "config")
        for (k in o.keys()) ev[k] = plain(o.get(k))
        if (o.has("width") && o.has("height")) {
            val w = o.optInt("width")
            val h = o.optInt("height")
            if (w != width || h != height) {
                // new geometry (e.g. the phone rotated): restart the decoder on the next keyframe
                synchronized(codecLock) { releaseDecoderLocked() }
                width = w
                height = h
            }
        }
        emit(ev)
    }

    /** JSON values the Flutter channel codec can carry (nested objects become maps). */
    private fun plain(v: Any?): Any? = when (v) {
        is JSONObject -> v.keys().asSequence().associateWith { plain(v.get(it)) }
        is org.json.JSONArray -> (0 until v.length()).map { plain(v.get(it)) }
        JSONObject.NULL -> null
        else -> v
    }

    // ------------------------------------------------------------ decoder --

    /** Finds SPS (7) and PPS (8) NAL units, returned with their 4-byte start codes. */
    private fun extractParams(buf: ByteArray, len: Int): Pair<ByteArray, ByteArray>? {
        val starts = ArrayList<Int>()     // offsets of NAL payload (after start code)
        val codeStarts = ArrayList<Int>() // offsets of the start code itself
        var i = 0
        while (i + 3 <= len) {
            if (buf[i].toInt() == 0 && buf[i + 1].toInt() == 0) {
                if (buf[i + 2].toInt() == 1) {
                    codeStarts.add(i); starts.add(i + 3); i += 3; continue
                }
                if (i + 4 <= len && buf[i + 2].toInt() == 0 && buf[i + 3].toInt() == 1) {
                    codeStarts.add(i); starts.add(i + 4); i += 4; continue
                }
            }
            i++
        }
        var sps: ByteArray? = null
        var pps: ByteArray? = null
        val prefix = byteArrayOf(0, 0, 0, 1)
        for (k in starts.indices) {
            val begin = starts[k]
            if (begin >= len) continue
            val end = if (k + 1 < starts.size) codeStarts[k + 1] else len
            when (buf[begin].toInt() and 0x1f) {
                7 -> sps = prefix + buf.copyOfRange(begin, end)
                8 -> pps = prefix + buf.copyOfRange(begin, end)
            }
        }
        return if (sps != null && pps != null) Pair(sps!!, pps!!) else null
    }

    /**
     * Low-latency decoder settings, most aggressive first (the first that
     * configures wins). Vendor keys are the ones Moonlight uses per chip family.
     */
    private fun buildFormat(sps: ByteArray, pps: ByteArray, level: Int, name: String): MediaFormat {
        val w = if (width > 0) width else 1920
        val h = if (height > 0) height else 1080
        val n = name.lowercase()
        return MediaFormat.createVideoFormat(MIME, w, h).apply {
            setByteBuffer("csd-0", ByteBuffer.wrap(sps))
            setByteBuffer("csd-1", ByteBuffer.wrap(pps))
            setInteger(MediaFormat.KEY_MAX_INPUT_SIZE, maxOf(w * h, 1 shl 20))
            if (level <= 2) {
                if (Build.VERSION.SDK_INT >= 30) setInteger(MediaFormat.KEY_LOW_LATENCY, 1)
                setInteger(MediaFormat.KEY_PRIORITY, 0) // realtime
            }
            if (level <= 1 && Build.VERSION.SDK_INT >= 26) {
                when {
                    n.contains("qcom") || n.contains("qti") -> {
                        setInteger("vendor.qti-ext-dec-picture-order.enable", 1)
                        setInteger("vendor.qti-ext-dec-low-latency.enable", 1)
                    }
                    n.contains("exynos") -> setInteger("vendor.rtc-ext-dec-low-latency.enable", 1)
                    n.contains("hisi") || n.contains("kirin") -> {
                        setInteger("vendor.hisi-ext-low-latency-video-dec.video-scene-for-low-latency-req", 1)
                        setInteger("vendor.hisi-ext-low-latency-video-dec.video-scene-for-low-latency-rdy", -1)
                    }
                    n.contains("amlogic") -> setInteger("vendor.low-latency.enable", 1)
                }
            }
            // MediaTek (and Amlogic) read this through their ACodec patches.
            if (level == 0) setInteger("vdec-lowlatency", 1)
        }
    }

    private fun configureLocked(sps: ByteArray, pps: ByteArray): Boolean {
        val w = if (width > 0) width else 1920
        val h = if (height > 0) height else 1080
        producer.setSize(w, h)
        val surface = producer.surface
        for (level in 0..3) {
            val ht = HandlerThread("ecosystem-codec").also { it.start() }
            var c: MediaCodec? = null
            try {
                c = MediaCodec.createDecoderByType(MIME)
                inputSlots.clear()
                c.setCallback(object : MediaCodec.Callback() {
                    override fun onInputBufferAvailable(mc: MediaCodec, index: Int) {
                        inputSlots.offer(index)
                    }

                    override fun onOutputBufferAvailable(mc: MediaCodec, index: Int, info: MediaCodec.BufferInfo) {
                        try {
                            mc.releaseOutputBuffer(index, true) // render immediately
                            rendered.incrementAndGet()
                        } catch (_: IllegalStateException) {}
                    }

                    override fun onError(mc: MediaCodec, e: MediaCodec.CodecException) {
                        codecBroken = true
                    }

                    override fun onOutputFormatChanged(mc: MediaCodec, format: MediaFormat) {}
                }, Handler(ht.looper))
                c.configure(buildFormat(sps, pps, level, c.name), surface, null, 0)
                c.start()
                codec = c
                codecThread = ht
                codecBroken = false
                emit(mapOf("event" to "decoder", "name" to c.name, "low_latency" to (level <= 2)))
                return true
            } catch (e: Exception) {
                try { c?.release() } catch (_: Exception) {}
                ht.quitSafely()
                if (level == 3) emit(mapOf("event" to "error", "message" to "decoder: ${e.message}"))
            }
        }
        return false
    }

    private fun releaseDecoderLocked() {
        codec?.let {
            try { it.stop() } catch (_: Exception) {}
            try { it.release() } catch (_: Exception) {}
        }
        codec = null
        codecThread?.quitSafely()
        codecThread = null
        inputSlots.clear()
    }

    private fun feed(buf: ByteArray, len: Int) {
        synchronized(codecLock) {
            if (!surfaceValid) return
            if (codecBroken) {
                releaseDecoderLocked()
                codecBroken = false
            }
            if (codec == null) {
                val params = extractParams(buf, len)
                if (params == null) {
                    requestKeyframe() // need an IDR (with SPS/PPS) to start decoding
                    return
                }
                if (!configureLocked(params.first, params.second)) return
            }
            val c = codec ?: return
            val idx = inputSlots.poll(400, TimeUnit.MILLISECONDS)
            if (idx == null) {
                // Decoder stalled: this frame is lost, so resync from a fresh keyframe.
                requestKeyframe()
                return
            }
            try {
                val ib = c.getInputBuffer(idx) ?: return
                ib.clear()
                if (len > ib.capacity()) {
                    requestKeyframe()
                    return
                }
                ib.put(buf, 0, len)
                c.queueInputBuffer(idx, 0, len, SystemClock.elapsedRealtimeNanos() / 1000, 0)
            } catch (e: IllegalStateException) {
                releaseDecoderLocked()
                requestKeyframe()
            }
        }
    }
}
