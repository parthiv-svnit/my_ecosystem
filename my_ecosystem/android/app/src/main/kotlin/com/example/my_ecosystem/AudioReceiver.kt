package com.example.my_ecosystem

import android.media.AudioAttributes
import android.media.AudioFormat
import android.media.AudioTrack
import android.media.MediaCodec
import android.media.MediaFormat
import android.os.Build
import org.json.JSONObject
import java.io.BufferedInputStream
import java.io.DataInputStream
import java.io.IOException
import java.net.InetSocketAddress
import java.net.Socket
import java.nio.ByteBuffer
import java.nio.ByteOrder
import kotlin.concurrent.thread

/**
 * Plays another device's sound (an audio channel through the node's local
 * proxy): Opus packets decoded by MediaCodec into a low-latency AudioTrack.
 *
 * Live sound must stay live: what's queued for playback is kept between
 * about 60 and 200 ms. When the network delivers a burst after a stall,
 * packets that would push it past that are dropped instead of played late.
 */
class AudioReceiver(
    private val id: String,
    private val host: String,
    private val port: Int,
    private val hello: String,
    private val emit: (Map<String, Any?>) -> Unit,
) {
    companion object {
        private const val RATE = 48_000
        private const val PKT_CONFIG = 0
        private const val PKT_OPUS = 7
        private const val START_MS = 60 // queued before playback starts
        private const val MAX_MS = 200 // more than this queued: drop
    }

    @Volatile private var running = false
    private var socket: Socket? = null
    private var codec: MediaCodec? = null
    private var track: AudioTrack? = null
    private var channels = 2
    private var written = 0L // frames handed to the track
    private var playing = false
    private var dropped = 0
    private var pts = 0L

    fun start() {
        running = true
        thread(name = "ecosystem-audio", isDaemon = true) { run() }
    }

    fun stop() {
        running = false
        try { socket?.close() } catch (_: Exception) {}
    }

    private fun event(name: String, extra: Map<String, Any?> = emptyMap()) =
        emit(mapOf("event" to "audio", "id" to id, "state" to name) + extra)

    private fun run() {
        try {
            val s = Socket()
            s.tcpNoDelay = true
            s.connect(InetSocketAddress(host, port), 5000)
            socket = s
            s.getOutputStream().apply {
                write("HELLO $hello\n".toByteArray(Charsets.UTF_8))
                flush()
            }
            val input = DataInputStream(BufferedInputStream(s.getInputStream(), 1 shl 15))
            val line = VideoStream.readLine(input)
            if (!line.startsWith("OK")) {
                event("error", mapOf("message" to line.ifEmpty { "no answer" }))
                return
            }
            event("open", mapOf("info" to line.substringAfter(' ', "{}")))
            var buf = ByteArray(4096)
            while (running) {
                val type = input.readUnsignedByte()
                val len = input.readInt()
                if (len < 0 || len > (1 shl 20)) throw IOException("bad packet length $len")
                if (len > buf.size) buf = ByteArray(len)
                input.readFully(buf, 0, len)
                when (type) {
                    PKT_CONFIG -> config(JSONObject(String(buf, 0, len, Charsets.UTF_8)))
                    PKT_OPUS -> play(buf, len)
                }
            }
        } catch (e: Exception) {
            if (running) event("error", mapOf("message" to (e.message ?: e.toString())))
        } finally {
            release()
            if (running) event("closed")
            running = false
        }
    }

    private fun config(j: JSONObject) {
        if (j.has("status")) {
            event("status", mapOf("status" to j.optString("status"), "error" to j.optString("error")))
            return
        }
        val ch = j.optInt("channels", 2).coerceIn(1, 2)
        if (codec != null && ch == channels) return
        release()
        channels = ch
        val fmt = MediaFormat.createAudioFormat(MediaFormat.MIMETYPE_AUDIO_OPUS, RATE, ch)
        // Opus identification header, then codec delay and seek pre-roll in ns
        val head = ByteBuffer.allocate(19).order(ByteOrder.LITTLE_ENDIAN)
        head.put("OpusHead".toByteArray()).put(1).put(ch.toByte()).putShort(0).putInt(RATE).putShort(0).put(0)
        fmt.setByteBuffer("csd-0", ByteBuffer.wrap(head.array()))
        fmt.setByteBuffer("csd-1", ByteBuffer.allocate(8).order(ByteOrder.nativeOrder()).putLong(0, 0L))
        fmt.setByteBuffer("csd-2", ByteBuffer.allocate(8).order(ByteOrder.nativeOrder()).putLong(0, 80_000_000L))
        val c = MediaCodec.createDecoderByType(MediaFormat.MIMETYPE_AUDIO_OPUS)
        c.configure(fmt, null, null, 0)
        c.start()
        codec = c
        val mask = if (ch == 1) AudioFormat.CHANNEL_OUT_MONO else AudioFormat.CHANNEL_OUT_STEREO
        val min = AudioTrack.getMinBufferSize(RATE, mask, AudioFormat.ENCODING_PCM_16BIT)
        val b = AudioTrack.Builder()
            .setAudioAttributes(AudioAttributes.Builder().setUsage(AudioAttributes.USAGE_MEDIA)
                .setContentType(AudioAttributes.CONTENT_TYPE_MUSIC).build())
            .setAudioFormat(AudioFormat.Builder().setEncoding(AudioFormat.ENCODING_PCM_16BIT).setSampleRate(RATE)
                .setChannelMask(mask).build())
            .setBufferSizeInBytes(maxOf(min, RATE / 1000 * MAX_MS * 2 * ch * 2))
            .setTransferMode(AudioTrack.MODE_STREAM)
        if (Build.VERSION.SDK_INT >= 26) b.setPerformanceMode(AudioTrack.PERFORMANCE_MODE_LOW_LATENCY)
        track = b.build()
        written = 0
        playing = false
        event("playing", mapOf("channels" to ch, "source" to j.optString("source")))
    }

    /** Frames handed to the track but not played yet. */
    private fun queuedMs(t: AudioTrack): Long {
        val head = t.playbackHeadPosition.toLong() and 0xffffffffL
        return (written - head).coerceAtLeast(0) * 1000 / RATE
    }

    private fun play(data: ByteArray, len: Int) {
        val c = codec ?: return
        val t = track ?: return
        if (playing && queuedMs(t) > MAX_MS) {
            dropped++ // a burst after a stall: skip it rather than play everything late
            return
        }
        val ix = c.dequeueInputBuffer(10_000)
        if (ix >= 0) {
            val ib = c.getInputBuffer(ix)
            ib?.clear()
            ib?.put(data, 0, len)
            c.queueInputBuffer(ix, 0, if (ib != null) len else 0, pts, 0)
            pts += 20_000
        }
        val info = MediaCodec.BufferInfo()
        while (true) {
            val ox = c.dequeueOutputBuffer(info, 0)
            if (ox < 0) break
            val ob = c.getOutputBuffer(ox)
            if (ob != null && info.size > 0) {
                val pcm = ByteArray(info.size)
                ob.position(info.offset)
                ob.get(pcm)
                val n = t.write(pcm, 0, pcm.size, AudioTrack.WRITE_NON_BLOCKING)
                if (n > 0) written += n / (2 * channels)
            }
            c.releaseOutputBuffer(ox, false)
        }
        if (!playing && written * 1000 / RATE >= START_MS) {
            t.play()
            playing = true
        }
    }

    private fun release() {
        try { codec?.stop() } catch (_: Exception) {}
        try { codec?.release() } catch (_: Exception) {}
        codec = null
        try { track?.stop() } catch (_: Exception) {}
        try { track?.release() } catch (_: Exception) {}
        track = null
    }
}
