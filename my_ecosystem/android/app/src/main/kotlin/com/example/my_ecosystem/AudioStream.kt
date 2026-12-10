package com.example.my_ecosystem

import android.media.AudioRecord
import android.media.MediaCodec
import android.media.MediaCodecList
import android.media.MediaFormat
import android.os.Build
import org.json.JSONObject
import java.io.InputStream
import java.io.OutputStream
import java.util.concurrent.LinkedBlockingDeque
import java.util.concurrent.TimeUnit
import kotlin.concurrent.thread

/**
 * Sound for a viewer: 20 ms blocks of PCM from an [AudioRecord], encoded to
 * Opus by MediaCodec (Android 10+), sent as `[type u8][len u32 BE][payload]`
 * packets: type 0 = JSON config / status, type 7 = one Opus packet (20 ms).
 * Nothing comes back but the end of the connection. The caller has sent `OK`.
 *
 * Recording never waits for the network: packets go out from their own
 * thread, and when the link falls behind the oldest ones are dropped (a
 * moment of sound is lost instead of the delay growing). The viewer also
 * drops what arrives too late to play on time.
 *
 * Used by the app (playback capture, the microphone) and by the
 * direct-access helper (everything the phone plays).
 */
class AudioStream(
    private val out: OutputStream,
    private val input: InputStream,
    private val record: AudioRecord,
    private val source: String,
    hello: JSONObject,
    private val log: (String) -> Unit = {},
    /** Starts the recording (the helper needs a workaround on Android 11). */
    private val begin: (AudioRecord) -> Unit = { it.startRecording() },
) {
    companion object {
        const val RATE = 48_000
        const val PKT_CONFIG = 0
        const val PKT_OPUS = 7
        private const val FRAME = 960 // 20 ms at 48 kHz
        private const val MAX_QUEUED = 10 // packets (200 ms) waiting for the network

        /** This phone can encode Opus (an encoder ships with Android 10+). */
        fun supported(): Boolean = Build.VERSION.SDK_INT >= 29 && try {
            MediaCodecList(MediaCodecList.REGULAR_CODECS).findEncoderForFormat(
                MediaFormat.createAudioFormat(MediaFormat.MIMETYPE_AUDIO_OPUS, RATE, 2),
            ) != null
        } catch (_: Exception) {
            false
        }
    }

    @Volatile var running = true
        private set
    private val channels = record.channelCount.coerceIn(1, 2)
    private val bitrate = hello.optInt("bitrate_kbps", if (channels == 1) 32 else 96).coerceIn(16, 256) * 1000
    private val queue = LinkedBlockingDeque<Pair<Int, ByteArray>>()

    fun stop() {
        running = false
    }

    /** Runs until the viewer leaves, the recording fails or [stop]. */
    fun run() {
        var codec: MediaCodec? = null
        val sender = thread(name = "audio-send", isDaemon = true) { sendLoop() }
        thread(name = "audio-viewer", isDaemon = true) {
            // the viewer sends nothing: its end of the stream is the end of the session
            try {
                while (input.read() >= 0) {
                }
            } catch (_: Exception) {
            }
            running = false
            try { record.stop() } catch (_: Exception) {} // unblocks a waiting read()
        }
        try {
            val c = MediaCodec.createEncoderByType(MediaFormat.MIMETYPE_AUDIO_OPUS)
            codec = c
            val fmt = MediaFormat.createAudioFormat(MediaFormat.MIMETYPE_AUDIO_OPUS, RATE, channels).apply {
                setInteger(MediaFormat.KEY_BIT_RATE, bitrate)
                setInteger(MediaFormat.KEY_MAX_INPUT_SIZE, FRAME * channels * 2 * 4)
            }
            c.configure(fmt, null, null, MediaCodec.CONFIGURE_FLAG_ENCODE)
            c.start()
            begin(record)
            if (record.recordingState != AudioRecord.RECORDSTATE_RECORDING) throw IllegalStateException("recording didn't start")
            queue.add(PKT_CONFIG to JSONObject().put("codec", "opus").put("rate", RATE).put("channels", channels)
                .put("source", source).put("bitrate_kbps", bitrate / 1000).toString().toByteArray())
            log("audio: $source, $channels ch, ${bitrate / 1000} kbps via ${c.name}")
            val block = ByteArray(FRAME * channels * 2)
            val info = MediaCodec.BufferInfo()
            var frames = 0L
            while (running) {
                var got = 0
                while (got < block.size && running) {
                    val n = record.read(block, got, block.size - got)
                    if (n < 0) throw IllegalStateException("AudioRecord.read: $n")
                    got += n
                }
                if (!running) break
                val ix = c.dequeueInputBuffer(20_000)
                if (ix >= 0) {
                    val ib = c.getInputBuffer(ix)
                    val len = if (ib != null) minOf(got, ib.remaining()) else 0
                    if (ib != null) {
                        ib.clear()
                        ib.put(block, 0, len)
                    }
                    c.queueInputBuffer(ix, 0, len, frames * 1_000_000L / RATE, 0)
                    frames += len / (2 * channels)
                    if (frames in RATE.toLong() until RATE.toLong() + FRAME && silenced()) {
                        // Android records silence for apps it doesn't let listen right now
                        queue.add(PKT_CONFIG to JSONObject().put("status", "silenced").toString().toByteArray())
                    }
                }
                while (true) {
                    val ox = c.dequeueOutputBuffer(info, 0)
                    if (ox < 0) break
                    val ob = c.getOutputBuffer(ox)
                    if (ob != null && info.size > 0 && info.flags and MediaCodec.BUFFER_FLAG_CODEC_CONFIG == 0) {
                        val pkt = ByteArray(info.size)
                        ob.position(info.offset)
                        ob.get(pkt)
                        queue.add(PKT_OPUS to pkt)
                        while (queue.size > MAX_QUEUED) queue.pollFirst() // the link is behind: drop the oldest
                    }
                    c.releaseOutputBuffer(ox, false)
                }
            }
        } catch (e: Exception) {
            if (running) {
                log("audio: $e")
                queue.add(PKT_CONFIG to JSONObject().put("status", "audio_failed").put("error", e.message ?: e.toString())
                    .toString().toByteArray())
                Thread.sleep(300) // let the status go out
            }
        } finally {
            running = false
            try { record.stop() } catch (_: Exception) {}
            try { record.release() } catch (_: Exception) {}
            try { codec?.stop() } catch (_: Exception) {}
            try { codec?.release() } catch (_: Exception) {}
            sender.join(1000)
        }
    }

    private fun silenced(): Boolean = Build.VERSION.SDK_INT >= 29 && try {
        record.activeRecordingConfiguration?.isClientSilenced == true
    } catch (_: Exception) {
        false
    }

    private fun sendLoop() {
        try {
            while (running || queue.isNotEmpty()) {
                val (type, payload) = queue.pollFirst(200, TimeUnit.MILLISECONDS) ?: continue
                synchronized(out) {
                    out.write(type)
                    out.write(payload.size ushr 24)
                    out.write(payload.size ushr 16)
                    out.write(payload.size ushr 8)
                    out.write(payload.size)
                    out.write(payload)
                    out.flush()
                }
            }
        } catch (_: Exception) {
            running = false
        }
    }
}
