package com.example.my_ecosystem

import java.io.ByteArrayOutputStream
import kotlin.math.max

/**
 * H.264 SPS helper.
 *
 * Many phone decoders (Exynos, MediaTek, older Qualcomm) hold several frames
 * before showing the first one unless the stream says it never reorders
 * frames. Encoders rarely say so, which shows up as a picture that lags
 * behind or freezes on a static screen. [patchAccessUnit] rewrites each SPS
 * with `bitstream_restriction` = no reordering, a one-frame buffer: every
 * frame is shown the moment it is decoded.
 */
object Sps {
    /** True if the first NAL unit of an Annex-B buffer is an SPS. */
    fun startsWithSps(d: ByteArray): Boolean {
        var i = 0
        while (i < d.size && i < 4 && d[i].toInt() == 0) i++
        return i >= 2 && i + 1 < d.size && d[i].toInt() == 1 && (d[i + 1].toInt() and 0x1f) == 7
    }

    /** NAL units of an Annex-B buffer as [startCodeOffset, payloadOffset, end]. */
    fun nals(buf: ByteArray, len: Int): List<IntArray> {
        val res = ArrayList<IntArray>()
        var cur: IntArray? = null
        var i = 0
        while (i + 2 < len) {
            if (buf[i].toInt() == 0 && buf[i + 1].toInt() == 0 && buf[i + 2].toInt() == 1) {
                val code = if (i > 0 && buf[i - 1].toInt() == 0) i - 1 else i
                cur?.let { it[2] = code; res.add(it) }
                cur = intArrayOf(code, i + 3, len)
                i += 3
            } else {
                i++
            }
        }
        cur?.let { res.add(it) }
        return res
    }

    /** Returns the access unit with every SPS made low-latency, or null if nothing had to change. */
    fun patchAccessUnit(buf: ByteArray, len: Int): ByteArray? {
        val units = nals(buf, len)
        var changed = false
        val out = ByteArrayOutputStream(len + 16)
        for (u in units) {
            val (code, start, end) = Triple(u[0], u[1], u[2])
            out.write(buf, code, start - code)
            val fixed = if (end > start && (buf[start].toInt() and 0x1f) == 7) {
                try {
                    lowLatency(buf.copyOfRange(start, end))
                } catch (_: Exception) {
                    null
                }
            } else null
            if (fixed != null) {
                out.write(fixed)
                changed = true
            } else {
                out.write(buf, start, end - start)
            }
        }
        return if (changed) out.toByteArray() else null
    }

    /** One SPS NAL (header byte + payload, no start code) -> rewritten, or null if already fine. */
    fun lowLatency(nal: ByteArray): ByteArray? {
        if (nal.size < 4 || (nal[0].toInt() and 0x1f) != 7) return null
        val r = Reader(unescape(nal, 1))
        val w = Writer()
        fun cu(n: Int) = r.u(n).also { w.u(n, it) }
        fun cue() = r.ue().also { w.ue(it) }
        fun cse() = r.se().also { w.se(it) }
        fun hrd() {
            val cpb = cue()
            cu(4); cu(4)
            for (i in 0..cpb) {
                cue(); cue(); cu(1)
            }
            cu(5); cu(5); cu(5); cu(5)
        }

        val profile = cu(8).toInt()
        cu(8) // constraint flags + reserved
        cu(8) // level
        cue() // seq_parameter_set_id
        if (profile in intArrayOf(100, 110, 122, 244, 44, 83, 86, 118, 128, 138, 139, 134, 135)) {
            val chroma = cue()
            if (chroma == 3L) cu(1)
            cue(); cue() // bit depths
            cu(1) // qpprime_y_zero_transform_bypass
            if (cu(1) == 1L) {
                for (i in 0 until if (chroma != 3L) 8 else 12) {
                    if (cu(1) == 1L) {
                        val size = if (i < 6) 16 else 64
                        var last = 8L
                        var next = 8L
                        for (j in 0 until size) {
                            if (next != 0L) next = (last + cse() + 256) % 256
                            last = if (next == 0L) last else next
                        }
                    }
                }
            }
        }
        cue() // log2_max_frame_num_minus4
        when (cue()) { // pic_order_cnt_type
            0L -> cue()
            1L -> {
                cu(1); cse(); cse()
                val n = cue()
                for (i in 0 until n) cse()
            }
        }
        val refFrames = cue()
        cu(1) // gaps_in_frame_num_value_allowed
        cue(); cue() // size in macroblocks
        if (cu(1) == 0L) cu(1) // frame_mbs_only / mb_adaptive_frame_field
        cu(1) // direct_8x8_inference
        if (cu(1) == 1L) { cue(); cue(); cue(); cue() } // cropping
        val dec = max(1L, refFrames)
        val hasVui = r.u(1) == 1L
        w.u(1, 1)
        if (hasVui) {
            if (cu(1) == 1L && cu(8) == 255L) { cu(16); cu(16) } // aspect ratio
            if (cu(1) == 1L) cu(1) // overscan
            if (cu(1) == 1L) { // video signal type
                cu(3); cu(1)
                if (cu(1) == 1L) { cu(8); cu(8); cu(8) }
            }
            if (cu(1) == 1L) { cue(); cue() } // chroma location
            if (cu(1) == 1L) { cu(32); cu(32); cu(1) } // timing
            val nalHrd = cu(1)
            if (nalHrd == 1L) hrd()
            val vclHrd = cu(1)
            if (vclHrd == 1L) hrd()
            if (nalHrd == 1L || vclHrd == 1L) cu(1) // low_delay_hrd
            cu(1) // pic_struct_present
            if (r.u(1) == 1L) {
                val mv = r.u(1)
                val bytes = r.ue()
                val bits = r.ue()
                val mvh = r.ue()
                val mvv = r.ue()
                val reorder = r.ue()
                val buffering = r.ue()
                if (reorder == 0L && buffering <= dec) return null // already immediate output
                w.u(1, 1); w.u(1, mv); w.ue(bytes); w.ue(bits); w.ue(mvh); w.ue(mvv)
                w.ue(0); w.ue(dec)
            } else {
                restriction(w, dec)
            }
        } else {
            repeat(8) { w.u(1, 0) } // no aspect/overscan/signal/chroma/timing/hrd/hrd/pic_struct
            restriction(w, dec)
        }
        w.trailing()
        return byteArrayOf(nal[0]) + escape(w.bytes())
    }

    private fun restriction(w: Writer, dec: Long) {
        w.u(1, 1) // bitstream_restriction_flag
        w.u(1, 1) // motion_vectors_over_pic_boundaries
        w.ue(2) // max_bytes_per_pic_denom
        w.ue(1) // max_bits_per_mb_denom
        w.ue(16); w.ue(16) // log2_max_mv_length h / v
        w.ue(0) // max_num_reorder_frames: output every frame immediately
        w.ue(dec) // max_dec_frame_buffering
    }

    fun unescape(d: ByteArray, from: Int): ByteArray {
        val out = ByteArrayOutputStream(d.size)
        var zeros = 0
        for (i in from until d.size) {
            val b = d[i].toInt() and 0xff
            if (zeros >= 2 && b == 3) {
                zeros = 0
                continue
            }
            out.write(b)
            zeros = if (b == 0) zeros + 1 else 0
        }
        return out.toByteArray()
    }

    fun escape(d: ByteArray): ByteArray {
        val out = ByteArrayOutputStream(d.size + 8)
        var zeros = 0
        for (x in d) {
            val b = x.toInt() and 0xff
            if (zeros >= 2 && b <= 3) {
                out.write(3)
                zeros = 0
            }
            out.write(b)
            zeros = if (b == 0) zeros + 1 else 0
        }
        return out.toByteArray()
    }

    private class Reader(val d: ByteArray) {
        var pos = 0
        fun bit(): Long {
            if (pos >= d.size * 8) throw IllegalStateException("end of SPS")
            val b = (d[pos ushr 3].toInt() ushr (7 - (pos and 7))) and 1
            pos++
            return b.toLong()
        }

        fun u(n: Int): Long {
            var v = 0L
            repeat(n) { v = (v shl 1) or bit() }
            return v
        }

        fun ue(): Long {
            var zeros = 0
            while (bit() == 0L) {
                if (++zeros > 32) throw IllegalStateException("bad exp-golomb")
            }
            return if (zeros == 0) 0 else (1L shl zeros) - 1 + u(zeros)
        }

        fun se(): Long {
            val k = ue()
            return if (k and 1L == 1L) (k + 1) / 2 else -(k / 2)
        }
    }

    private class Writer {
        private val out = ByteArrayOutputStream()
        private var cur = 0
        private var n = 0
        fun bit(b: Long) {
            cur = (cur shl 1) or (b.toInt() and 1)
            if (++n == 8) {
                out.write(cur)
                cur = 0
                n = 0
            }
        }

        fun u(bits: Int, v: Long) {
            for (i in bits - 1 downTo 0) bit((v ushr i) and 1L)
        }

        fun ue(v: Long) {
            val x = v + 1
            val len = 64 - java.lang.Long.numberOfLeadingZeros(x)
            repeat(len - 1) { bit(0) }
            u(len, x)
        }

        fun se(v: Long) = ue(if (v > 0) 2 * v - 1 else -2 * v)

        fun trailing() {
            bit(1)
            while (n != 0) bit(0)
        }

        fun bytes(): ByteArray = out.toByteArray()
    }
}
