package com.example.my_ecosystem

import android.media.MediaCodec
import android.media.MediaCodecInfo
import android.media.MediaFormat
import android.os.Build
import android.os.Bundle
import android.view.Surface
import org.json.JSONObject
import java.io.ByteArrayOutputStream
import java.io.IOException
import java.io.InputStream
import java.io.OutputStream
import java.net.Socket
import kotlin.concurrent.thread
import kotlin.math.abs
import kotlin.math.max
import kotlin.math.min
import kotlin.math.roundToInt

/** Where the pixels come from: MediaProjection (the app) or a mirror display (the shell helper). */
interface CaptureSource {
    /** Display size in its current rotation, and its density. */
    fun displaySize(): Triple<Int, Int, Int>

    /** Mirrors the screen into [surface] (w x h). */
    fun attach(surface: Surface, w: Int, h: Int, dpi: Int): Boolean

    fun detach(surface: Surface)

    /** Makes the display draw one fresh frame (after frames were skipped). */
    fun refresh() {}

    /** False once the source can't deliver frames any more (e.g. the projection was stopped). */
    val alive: Boolean get() = true

    /** Blocks until the source can deliver (e.g. screen-capture consent); false = give up. */
    fun prepare(stream: VideoStream): Boolean = true

    /** No frame arrived after attaching: true = re-attached another way, false = give up, null = keep waiting. */
    fun noFrames(surface: Surface): Boolean? = null

    /** Frames are flowing with the current method. */
    fun gotFrames() {}
}

/**
 * One viewer's live H.264 stream from the hardware encoder.
 *
 * Wire (after the `OK {json}` line): `[type u8][len u32 BE][payload]`,
 * type 0 = JSON config / status / stats, type 4 = one Annex-B access unit.
 * Viewer -> host lines: `KEYFRAME`, `SET {json}`, `ACK <frames received>`.
 *
 * Flow control (viewers that send ACKs): when the oldest unacknowledged frame
 * is older than the link's base round trip plus a small budget, new frames are
 * skipped at the encoder input (PARAMETER_KEY_SUSPEND - the stream stays
 * decodable and nothing piles up in socket buffers), and the bitrate steps
 * down to what the link actually delivers; it climbs back while the link keeps
 * up. Latency stays close to the network round trip on any link, and the
 * picture is as sharp as the link allows.
 *
 * What's in flight may not be older than the base round trip plus a small
 * budget, never older than MAX_DELAY whatever the link, and may not hold more
 * bytes than the link delivered in that time (one big frame must not add
 * seconds of queue on a slow mobile upload).
 *
 * The base round trip has to be the link's, not one inflated by our own
 * backlog (a backlog would otherwise "become" the base and be kept for good).
 * A frame sent with nothing else in flight measures it as it is; when none
 * has been for a while (steady motion), the stream drains: it waits until
 * everything sent is acknowledged, and the next frame measures it.
 *
 * Waiting for the link alone doesn't mean the bitrate is too high: a mobile
 * link stalls for a moment every few seconds whatever the bitrate, and
 * catches up in a burst afterwards. The bitrate only steps down when the link
 * kept frames waiting for a couple of seconds without ever delivering faster
 * than the encoder.
 */
class VideoStream(
    private val sock: Socket,
    private val input: InputStream,
    private val out: OutputStream,
    hello: JSONObject,
    private val source: CaptureSource,
    private val log: (String) -> Unit = {},
) {
    companion object {
        const val PKT_CONFIG = 0
        const val PKT_H264 = 4
        private const val MIME = MediaFormat.MIMETYPE_VIDEO_AVC
        private const val RING = 512
        private const val MIN_BITRATE = 300_000
        private const val PROBE_EVERY = 8_000_000_000L // ns without a frame into an empty pipe before a drain
        private const val PROBE_EVERY_REMOTE = 15_000_000_000L // ...over the internet (a drain costs a round trip)
        private const val MAX_DELAY = 1_000_000_000L // ns a frame may be in flight, whatever the link
        private const val STALL_MIN = 2_000_000_000L // ns without an acknowledgement before giving up on
        private const val STALL_MAX = 6_000_000_000L // what's in flight (4 budgets, within these bounds)
        private const val RTT_BUCKET = 10_000_000_000L // base round trip = minimum over the last 3 of these
        private const val BW_BUCKET = 2_000_000_000L // link rate = maximum delivery rate over the last 5
        private const val SEC = 1_000_000_000L
        private const val MS = 1_000_000L

        fun readLine(input: InputStream): String {
            val b = ByteArrayOutputStream()
            while (b.size() < 65536) {
                val x = input.read()
                if (x < 0) throw IOException("closed")
                if (x == '\n'.code) break
                b.write(x)
            }
            return b.toString("UTF-8").trimEnd('\r')
        }
    }

    @Volatile
    var running = true
        private set
    @Volatile private var restart = false
    @Volatile private var maxSide = hello.optInt("max_height", 0) // 0 = native resolution
    @Volatile private var fps = hello.optInt("fps", 60).coerceIn(10, 120)
    @Volatile private var target = mbps(hello.optDouble("bitrate_mbps", 12.0))
    // remote viewers ask to start low and climb (a big first burst would sit in a slow link)
    @Volatile private var bitrate = hello.optDouble("start_mbps", 0.0).let { if (it > 0) min(target, mbps(it)) else target }
    private val acks = hello.optBoolean("ack", false)
    private val remote = hello.optBoolean("remote", false) || hello.optDouble("start_mbps", 0.0) > 0
    private val startLevel = hello.optInt("enc_level", 0).coerceIn(0, 2) // diagnostics
    private val outLock = Object()
    @Volatile private var codec: MediaCodec? = null

    // ---- flow control (guarded by fc) ----
    private val fc = Object()
    private val sendTimes = LongArray(RING)
    private val sendSizes = IntArray(RING)
    private var sent = 0L
    private var acked = 0L
    private val rttMin = longArrayOf(Long.MAX_VALUE, Long.MAX_VALUE, Long.MAX_VALUE)
    private var rttBucketStart = 0L
    private var inflightBytes = 0L
    private var ackedBytes = 0L
    private val ackLog = ArrayDeque<LongArray>() // [time, ackedBytes]
    private val bwMax = DoubleArray(5) // bytes/s per BW_BUCKET
    private var bwBucketStart = 0L
    private var lastRtt = 0L
    private var srtt = 0.0   // smoothed round trip, ns...
    private var rttvar = 0.0 // ...and its mean deviation (jitter), as TCP keeps them
    private var cleanAt = System.nanoTime() // last frame sent with nothing else in flight
    private var probingSince = 0L
    private var lastAckAt = System.nanoTime() // or the last stall reset
    @Volatile private var suspended = false
    private var suspendStart = 0L
    private var suspendedNs = 0L
    private var windowStart = 0L
    private var windowBytes = 0L
    private var windowFrames = 0
    private var calm = 0
    private var tight = 0 // seconds in a row the link held frames back without delivering faster
    private val held = ArrayDeque<Double>() // share of each of the last seconds spent suspended

    private fun mbps(v: Double) = (v * 1e6).toInt().coerceIn(MIN_BITRATE, 120_000_000)

    fun close() {
        running = false
        try {
            sock.close()
        } catch (_: Exception) {
        }
    }

    private fun send(type: Int, payload: ByteArray) {
        synchronized(outLock) {
            out.write(type)
            out.write(payload.size ushr 24); out.write(payload.size ushr 16); out.write(payload.size ushr 8); out.write(payload.size)
            out.write(payload)
            out.flush()
        }
    }

    private fun config(j: JSONObject) = send(PKT_CONFIG, j.toString().toByteArray())

    fun status(s: String) = config(JSONObject().put("status", s))

    /** Something about the picture changed (from any thread): the viewer gets it as a config packet. */
    fun tell(j: JSONObject) {
        try {
            config(j)
        } catch (_: Exception) {
            // the viewer left: the stream's own loop notices
        }
    }

    /** Runs until the viewer leaves or the source dies. The caller has sent `OK`. */
    fun run() {
        thread(name = "video-ctl", isDaemon = true) { readControl() }
        try {
            if (!source.prepare(this)) return
            while (running && source.alive) {
                if (!encode()) Thread.sleep(400)
            }
        } catch (e: Exception) {
            log("video: ${e.message}")
        } finally {
            running = false
            close()
        }
    }

    // ------------------------------------------------------------- encoder --

    private fun align(v: Int, a: Int) = max(a, v / a * a)

    /** Video size for the display: native (or capped by the viewer), within what the encoder supports. */
    private fun videoSize(caps: MediaCodecInfo.VideoCapabilities?, dw: Int, dh: Int): Pair<Int, Int> {
        var scale = 1.0
        val cap = maxSide
        if (cap > 0 && max(dw, dh) > cap) scale = cap.toDouble() / max(dw, dh)
        val wa = max(16, caps?.widthAlignment ?: 16)
        val ha = max(16, caps?.heightAlignment ?: 16)
        for (i in 0 until 24) {
            val w = align((dw * scale).roundToInt(), wa)
            val h = align((dh * scale).roundToInt(), ha)
            val ok = caps == null || try {
                caps.areSizeAndRateSupported(w, h, fps.toDouble()) || (i > 8 && caps.isSizeSupported(w, h))
            } catch (_: Exception) {
                true
            }
            if (ok) return Pair(w, h)
            scale *= 0.9
        }
        return Pair(align((dw * scale).roundToInt(), 16), align((dh * scale).roundToInt(), 16))
    }

    private fun format(w: Int, h: Int, level: Int, caps: MediaCodecInfo.CodecCapabilities?) =
        MediaFormat.createVideoFormat(MIME, w, h).apply {
            setInteger(MediaFormat.KEY_COLOR_FORMAT, MediaCodecInfo.CodecCapabilities.COLOR_FormatSurface)
            setInteger(MediaFormat.KEY_BIT_RATE, bitrate)
            setInteger(MediaFormat.KEY_FRAME_RATE, fps)
            setInteger(MediaFormat.KEY_I_FRAME_INTERVAL, 10)
            // keep frames coming on a static screen so a (re)started decoder gets a picture
            setLong(MediaFormat.KEY_REPEAT_PREVIOUS_FRAME_AFTER, 100_000)
            if (level <= 1) {
                setInteger(MediaFormat.KEY_PRIORITY, 0) // realtime
                if (Build.VERSION.SDK_INT >= 29) setFloat(MediaFormat.KEY_MAX_FPS_TO_ENCODER, fps.toFloat())
                if (Build.VERSION.SDK_INT >= 30) setInteger(MediaFormat.KEY_LATENCY, 1)
            }
            if (level == 0 && caps != null) {
                // High profile: noticeably sharper text at the same bitrate (no B-frames on MediaCodec by default)
                val high = caps.profileLevels.filter { it.profile == MediaCodecInfo.CodecProfileLevel.AVCProfileHigh }
                if (high.isNotEmpty()) {
                    setInteger(MediaFormat.KEY_PROFILE, MediaCodecInfo.CodecProfileLevel.AVCProfileHigh)
                    setInteger(MediaFormat.KEY_LEVEL, high.maxOf { it.level })
                }
            }
        }

    /** One encoder lifetime: until the display rotates, settings change or the viewer leaves. */
    private fun encode(): Boolean {
        restart = false
        val geometry = source.displaySize()
        val (dw, dh, dpi) = geometry
        val c = MediaCodec.createEncoderByType(MIME)
        val caps = try {
            c.codecInfo.getCapabilitiesForType(MIME)
        } catch (_: Exception) {
            null
        }
        val (w, h) = videoSize(caps?.videoCapabilities, dw, dh)
        var surface: Surface? = null
        for (level in startLevel..2) {
            try {
                c.configure(format(w, h, level, caps), null, null, MediaCodec.CONFIGURE_FLAG_ENCODE)
                surface = c.createInputSurface()
                break
            } catch (e: Exception) {
                log("encoder config $level failed: ${e.message}")
                try {
                    c.reset()
                } catch (_: Exception) {
                }
            }
        }
        if (surface == null) {
            c.release()
            status("encoder_failed")
            return false
        }
        c.start()
        codec = c
        suspended = false
        if (!source.attach(surface, w, h, dpi * w / max(1, dw))) {
            try { c.stop() } catch (_: Exception) {}
            c.release(); surface.release(); codec = null
            status("capture_failed")
            return false
        }
        config(JSONObject().put("width", w).put("height", h).put("encoder", c.name).put("fps", fps)
            .put("bitrate_kbps", bitrate / 1000).put("flow", acks))
        log("video ${w}x$h@$fps ${bitrate / 1000}kbps via ${c.name}")
        val info = MediaCodec.BufferInfo()
        var csd: ByteArray? = null
        var lastCheck = 0L
        var attachedAt = System.nanoTime()
        var frames = 0
        try {
            while (running && !restart && source.alive) {
                val idx = c.dequeueOutputBuffer(info, 20_000)
                val now = System.nanoTime()
                if (now - lastCheck > 250 * MS) {
                    lastCheck = now
                    if (source.displaySize() != geometry) restart = true // rotation / resolution change
                    adapt(now)
                    if (frames == 0 && now - attachedAt > 1500 * MS) {
                        attachedAt = now
                        if (source.noFrames(surface) == false) {
                            status("no_frames")
                            running = false
                        }
                    }
                }
                if (idx < 0) {
                    if (idx == MediaCodec.INFO_OUTPUT_FORMAT_CHANGED) log("encoder output format: ${c.outputFormat}")
                    evaluate(now)
                    continue
                }
                if (frames < 2) log("encoder output: size=${info.size} flags=${info.flags}")
                val buf = c.getOutputBuffer(idx)
                if (buf != null && info.size > 0) {
                    val data = ByteArray(info.size)
                    buf.position(info.offset)
                    buf.get(data)
                    if (info.flags and MediaCodec.BUFFER_FLAG_CODEC_CONFIG != 0) {
                        csd = data
                    } else {
                        val key = info.flags and MediaCodec.BUFFER_FLAG_KEY_FRAME != 0
                        val pkt = if (key && csd != null && !Sps.startsWithSps(data)) csd + data else data
                        send(PKT_H264, pkt)
                        sentFrame(pkt.size)
                        if (frames++ == 0) source.gotFrames()
                    }
                }
                c.releaseOutputBuffer(idx, false)
            }
        } finally {
            source.detach(surface)
            try { c.stop() } catch (_: Exception) {}
            try { c.release() } catch (_: Exception) {}
            surface.release()
            codec = null
        }
        return true
    }

    private fun params(b: Bundle) {
        try {
            codec?.setParameters(b)
        } catch (_: Exception) {
        }
    }

    // -------------------------------------------------------- flow control --

    /** Frames sent so far: a source can tell from it whether its picture is moving. */
    @Volatile var framesSent = 0L
        private set

    private fun sentFrame(size: Int) {
        val now = System.nanoTime()
        framesSent++
        synchronized(fc) {
            if (sent == acked) cleanAt = now
            sent++
            val i = (sent % RING).toInt()
            sendTimes[i] = now
            sendSizes[i] = size
            inflightBytes += size
            windowFrames++
        }
        evaluate(now)
    }

    private fun onAck(count: Long) {
        val now = System.nanoTime()
        synchronized(fc) {
            // A count that runs ahead of what was sent means "everything arrived" (not: ignore it
            // for good, which would leave the stream waiting).
            val n = min(count, sent)
            if (n <= acked) return
            lastAckAt = now
            var got = 0L
            var s = acked + 1
            while (s <= n) {
                if (sent - s < RING) got += sendSizes[(s % RING).toInt()]
                s++
            }
            windowBytes += got
            inflightBytes = max(0L, inflightBytes - got)
            ackedBytes += got
            if (sent - n < RING) {
                val rtt = now - sendTimes[(n % RING).toInt()]
                lastRtt = rtt
                if (srtt > 0) {
                    rttvar = 0.75 * rttvar + 0.25 * Math.abs(rtt - srtt)
                    srtt = 0.875 * srtt + 0.125 * rtt
                } else {
                    srtt = rtt.toDouble()
                }
                if (now - rttBucketStart > RTT_BUCKET) {
                    rttMin[2] = rttMin[1]; rttMin[1] = rttMin[0]; rttMin[0] = Long.MAX_VALUE
                    rttBucketStart = now
                }
                rttMin[0] = min(rttMin[0], rtt)
            }
            acked = n
            sampleLink(now)
        }
        evaluate(now)
    }

    /** Delivery rate over about one round trip; its recent maximum is what the link carries. */
    private fun sampleLink(now: Long) {
        ackLog.addLast(longArrayOf(now, ackedBytes))
        val span = max(50 * MS, baseRtt())
        while (ackLog.size > 2 && now - ackLog.elementAt(1)[0] >= span) ackLog.removeFirst()
        val first = ackLog.first()
        if (now - first[0] >= span / 2 && ackedBytes > first[1]) {
            if (now - bwBucketStart > BW_BUCKET) {
                for (k in bwMax.size - 1 downTo 1) bwMax[k] = bwMax[k - 1]
                bwMax[0] = 0.0
                bwBucketStart = now
            }
            bwMax[0] = max(bwMax[0], (ackedBytes - first[1]).toDouble() * SEC / (now - first[0]))
        }
    }

    private fun baseRtt(): Long {
        val m = rttMin.min()
        return if (m == Long.MAX_VALUE) 40 * MS else m
    }

    /** Base round trip plus room for the link's jitter (Wi-Fi and mobile radios hold single frames
     *  back 100+ ms now and then): twice its mean deviation, at most one more base round trip (at
     *  least 100 ms), so a backlog of our own can never pass for jitter. */
    private fun budget(): Long {
        val base = baseRtt()
        val jitter = min((2 * rttvar).toLong(), max(100 * MS, base))
        return min(MAX_DELAY, base + max(max(30 * MS, 2 * (SEC / max(1, fps))), jitter))
    }

    /** A drain waits a few round trips at most: on a link that stalls longer, it'd only freeze the picture. */
    private fun drainLimit(): Long = min(2 * SEC, max(250 * MS, 2 * baseRtt() + (4 * rttvar).toLong()))

    private fun setSuspended(s: Boolean, now: Long) {
        if (s == suspended) return
        suspended = s
        if (s) suspendStart = now else suspendedNs += now - suspendStart
        params(Bundle().apply { putInt(MediaCodec.PARAMETER_KEY_SUSPEND, if (s) 1 else 0) })
        if (!s) source.refresh() // the frame that was skipped last may be the one on screen now
    }

    /** Skip frames while the link is behind: nothing queues up, so latency stays low. */
    private fun evaluate(now: Long) {
        if (!acks) return
        synchronized(fc) {
            val inflight = sent - acked
            val budget = budget()
            val age = if (inflight > 0) now - sendTimes[((acked + 1) % RING).toInt()] else 0L
            val known = rttMin.min() != Long.MAX_VALUE
            // bytes the link delivers within one budget (0 = not measured yet)
            val linkBytes = bwMax.max() * budget / SEC * 1.25
            if (inflight > 0 && now - max(lastAckAt, sendTimes[((acked + 1) % RING).toInt()]) >
                min(STALL_MAX, max(STALL_MIN, 4 * budget))) {
                // Nothing acknowledged for a while: the link stalled. The stream is reliable, so
                // nothing was lost: forget what's in flight and go on, a frame now and then, rather
                // than freeze the picture for as long as the stall lasts.
                acked = sent
                inflightBytes = 0
                probingSince = 0L
                lastAckAt = now
                cleanAt = now
                setSuspended(false, now)
                return
            }
            if (probingSince != 0L) {
                // Draining: nothing new until all of it is acknowledged (briefly).
                if (inflight > 0 && now - probingSince < drainLimit()) {
                    setSuspended(true, now)
                    return
                }
                if (inflight > 0) cleanAt = now // it didn't empty in time: try again a while later
                probingSince = 0L
            }
            if (known && inflight > 0 && now - cleanAt >= if (remote) PROBE_EVERY_REMOTE else PROBE_EVERY) {
                probingSince = now
                setSuspended(true, now)
                return
            }
            val tooMuch = linkBytes > 0 && inflight > 0 && inflightBytes > linkBytes
            val behind = if (known) inflight > 0 && (age > budget || tooMuch) else inflight >= 3 // no RTT sample yet
            if (!suspended && (inflight >= RING / 2 || behind)) {
                setSuspended(true, now)
            } else if (suspended && (inflight == 0L || (age < budget / 2 && !tooMuch))) {
                setSuspended(false, now)
            }
        }
    }

    /** Once a second: fit the bitrate to the link, report stats to the viewer. */
    private fun adapt(now: Long) {
        val stats: JSONObject
        synchronized(fc) {
            if (windowStart == 0L) {
                windowStart = now
                return
            }
            val span = now - windowStart
            if (span < SEC) return
            val susp = suspendedNs + if (suspended) now - suspendStart else 0L
            val frac = susp.toDouble() / span
            val goodput = windowBytes * 8.0 * SEC / span
            var next = bitrate
            // fastest delivery in the last 2-4 s, bits/s (what got through, before the first samples)
            val peak = (max(bwMax[0], bwMax[1]) * 8).takeIf { it > 0 } ?: goodput
            held.addLast(frac)
            if (held.size > 4) held.removeFirst()
            tight = if (frac > 0.25 && peak < 1.15 * bitrate) tight + 1 else 0
            if (acks && tight >= 2) {
                calm = 0
                next = max(MIN_BITRATE, max(bitrate / 2, min((bitrate * 0.85).toInt(), (peak * 0.85).toInt())))
            } else if (acks && tight == 0) {
                calm++
                if (calm >= 2 && bitrate < target && held.average() < 0.1 && goodput >= 0.5 * bitrate) {
                    next = min(target, (bitrate * 1.15).toInt() + 300_000)
                }
            }
            if (!acks) next = target
            if (next != bitrate && abs(next - bitrate) > bitrate / 25) {
                bitrate = next
                params(Bundle().apply { putInt(MediaCodec.PARAMETER_KEY_VIDEO_BITRATE, next) })
            }
            stats = JSONObject()
                .put("rtt_ms", if (lastRtt > 0) lastRtt / MS else -1)
                .put("base_ms", baseRtt() / MS)
                .put("bitrate_kbps", bitrate / 1000)
                .put("fps", (windowFrames * SEC / span).toInt())
                .put("skipped", (frac * 100).roundToInt())
            windowStart = now
            windowBytes = 0
            windowFrames = 0
            suspendedNs = 0
            if (suspended) suspendStart = now
        }
        try {
            config(JSONObject().put("stats", stats))
        } catch (_: Exception) {
            close()
        }
    }

    // ------------------------------------------------------ viewer -> host --

    private fun readControl() {
        try {
            while (running) {
                val line = readLine(input).trim()
                when {
                    line.startsWith("ACK ") -> line.substring(4).trim().toLongOrNull()?.let { onAck(it) }
                    line.equals("KEYFRAME", true) -> {
                        params(Bundle().apply { putInt(MediaCodec.PARAMETER_KEY_REQUEST_SYNC_FRAME, 0) })
                        source.refresh()
                    }
                    line.startsWith("SET ") -> apply(JSONObject(line.substring(4)))
                }
            }
        } catch (_: Exception) {
            close()
        }
    }

    private fun apply(j: JSONObject) {
        val newSide = j.optInt("max_height", maxSide)
        val newFps = j.optInt("fps", fps).coerceIn(10, 120)
        if (j.has("bitrate_mbps")) {
            target = mbps(j.optDouble("bitrate_mbps"))
            if (!acks || bitrate > target) {
                bitrate = target
                params(Bundle().apply { putInt(MediaCodec.PARAMETER_KEY_VIDEO_BITRATE, bitrate) })
            }
        }
        if (newSide != maxSide || newFps != fps) {
            maxSide = newSide
            fps = newFps
            restart = true
        }
    }
}
