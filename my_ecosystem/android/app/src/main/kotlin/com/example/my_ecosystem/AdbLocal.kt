package com.example.my_ecosystem

import android.content.Context
import android.os.Build
import android.util.Base64
import java.io.DataInputStream
import java.io.File
import java.io.IOException
import java.io.OutputStream
import java.math.BigInteger
import java.net.InetSocketAddress
import java.net.Socket
import java.nio.ByteBuffer
import java.nio.ByteOrder
import java.security.KeyFactory
import java.security.KeyPairGenerator
import java.security.PrivateKey
import java.security.Signature
import java.security.interfaces.RSAPublicKey
import java.security.spec.PKCS8EncodedKeySpec

/**
 * A minimal adb client for this phone's own adbd, over TCP.
 *
 * The direct-access helper ([ShellMain]) runs as the shell user, started over
 * adb. Many phones restart adbd when the cable comes out (the USB mode resets),
 * and Android then ends everything adbd started, the helper included. During
 * the wired setup the PC turns on adb over TCP (port 5555, until the phone
 * restarts), so the app can start the helper again by itself, exactly the way
 * the PC does - with no cable and no PC around.
 *
 * adbd lets in only keys the user allowed: the first time, the phone asks
 * "Allow USB debugging?" for this app's key ("Always allow" keeps it).
 */
object AdbLocal {
    const val PORT = 5555

    private const val A_CNXN = 0x4e584e43
    private const val A_AUTH = 0x48545541
    private const val A_OPEN = 0x4e45504f
    private const val A_OKAY = 0x59414b4f
    private const val A_CLSE = 0x45534c43
    private const val A_WRTE = 0x45545257
    private const val A_STLS = 0x534c5453
    private const val VERSION = 0x01000001 // no data checksums
    private const val MAX_DATA = 256 * 1024
    private const val AUTH_TOKEN = 1
    private const val AUTH_SIGNATURE = 2
    private const val AUTH_RSAPUBLICKEY = 3

    enum class Result { OK, NOT_LISTENING, NOT_ALLOWED, FAILED }

    /** adbd listens on TCP here (a PC turned it on during this boot). */
    fun listening(): Boolean = try {
        Socket().use { it.connect(InetSocketAddress("127.0.0.1", PORT), 300) }
        true
    } catch (_: IOException) {
        false
    }

    /**
     * Runs [cmd] in a shell on this phone and returns its output. [askUser]: offer this
     * app's key when adbd doesn't know it yet - the phone shows its prompt - and wait up
     * to a minute for the answer. Without it, an unknown key just gives up (no prompt
     * appears out of the blue).
     */
    @Synchronized
    fun shell(ctx: Context, cmd: String, askUser: Boolean): Pair<Result, String> {
        val s = Socket()
        try {
            try {
                s.connect(InetSocketAddress("127.0.0.1", PORT), 500)
            } catch (_: IOException) {
                return Pair(Result.NOT_LISTENING, "")
            }
            s.tcpNoDelay = true
            s.soTimeout = 5000
            val input = DataInputStream(s.getInputStream().buffered())
            val out = s.getOutputStream()
            val keys = Keys.get(ctx)
            send(out, A_CNXN, VERSION, MAX_DATA, "host::\u0000".toByteArray())
            var signed = false
            var offered = false
            while (true) {
                val m = read(input)
                if (m.cmd == A_CNXN) break
                when (m.cmd) {
                    A_AUTH -> {
                        if (m.arg0 != AUTH_TOKEN) return Pair(Result.FAILED, "unexpected auth ${m.arg0}")
                        if (!signed) {
                            send(out, A_AUTH, AUTH_SIGNATURE, 0, keys.sign(m.data))
                            signed = true
                        } else if (askUser && !offered) {
                            send(out, A_AUTH, AUTH_RSAPUBLICKEY, 0, keys.publicKey + byteArrayOf(0))
                            offered = true
                            s.soTimeout = 60_000 // the user is reading the prompt
                        } else {
                            return Pair(Result.NOT_ALLOWED, "")
                        }
                    }
                    // the wireless-debugging port (TLS + pairing), not plain adb over TCP
                    A_STLS -> return Pair(Result.FAILED, "TLS required")
                }
            }
            s.soTimeout = 10_000
            send(out, A_OPEN, 1, 0, "shell:$cmd\u0000".toByteArray())
            val output = StringBuilder()
            var remote = 0
            while (true) {
                val m = read(input)
                when (m.cmd) {
                    A_OKAY -> remote = m.arg0
                    A_WRTE -> {
                        output.append(String(m.data, Charsets.UTF_8))
                        send(out, A_OKAY, 1, m.arg0, ByteArray(0))
                    }
                    A_CLSE -> {
                        // closed before it ever opened: adbd refused the service
                        if (remote == 0) return Pair(Result.FAILED, "shell refused")
                        send(out, A_CLSE, 1, remote, ByteArray(0))
                        return Pair(Result.OK, output.toString())
                    }
                }
            }
        } catch (e: Exception) {
            return Pair(if (e is java.net.SocketTimeoutException && askUser) Result.NOT_ALLOWED else Result.FAILED,
                e.toString())
        } finally {
            try {
                s.close()
            } catch (_: IOException) {
            }
        }
    }

    // ------------------------------------------------------------ messages --

    private class Message(val cmd: Int, val arg0: Int, val arg1: Int, val data: ByteArray)

    private fun send(out: OutputStream, cmd: Int, arg0: Int, arg1: Int, data: ByteArray) {
        var sum = 0
        for (b in data) sum += b.toInt() and 0xff
        val b = ByteBuffer.allocate(24 + data.size).order(ByteOrder.LITTLE_ENDIAN)
        b.putInt(cmd).putInt(arg0).putInt(arg1).putInt(data.size).putInt(sum).putInt(cmd.inv()).put(data)
        out.write(b.array())
        out.flush()
    }

    private fun read(input: DataInputStream): Message {
        val h = ByteArray(24)
        input.readFully(h)
        val b = ByteBuffer.wrap(h).order(ByteOrder.LITTLE_ENDIAN)
        val cmd = b.int
        val arg0 = b.int
        val arg1 = b.int
        val len = b.int
        b.int // data checksum: not used since adb 1.0.32
        if (b.int != cmd.inv() || len < 0 || len > 4 * MAX_DATA) throw IOException("bad adb message")
        val data = ByteArray(len)
        input.readFully(data)
        return Message(cmd, arg0, arg1, data)
    }

    // ---------------------------------------------------------------- keys --

    /** This app's adb key pair, made once and kept in the app's private storage. */
    private class Keys(private val private: PrivateKey, val publicKey: ByteArray) {
        /** adbd checks the token as a SHA-1 digest: PKCS#1 v1.5 over DigestInfo(SHA-1) + token. */
        fun sign(token: ByteArray): ByteArray = Signature.getInstance("NONEwithRSA").run {
            initSign(private)
            update(SHA1_DIGEST_INFO)
            update(token)
            sign()
        }

        companion object {
            private val SHA1_DIGEST_INFO =
                byteArrayOf(0x30, 0x21, 0x30, 0x09, 0x06, 0x05, 0x2b, 0x0e, 0x03, 0x02, 0x1a, 0x05, 0x00, 0x04, 0x14)
            private var cached: Keys? = null

            @Synchronized
            fun get(ctx: Context): Keys {
                cached?.let { return it }
                val dir = File(ctx.noBackupFilesDir, "adb").apply { mkdirs() }
                val privFile = File(dir, "adbkey")
                val pubFile = File(dir, "adbkey.pub")
                val keys = if (privFile.exists() && pubFile.exists()) {
                    Keys(KeyFactory.getInstance("RSA").generatePrivate(PKCS8EncodedKeySpec(privFile.readBytes())),
                        pubFile.readBytes())
                } else {
                    val kp = KeyPairGenerator.getInstance("RSA").apply { initialize(2048) }.generateKeyPair()
                    val pub = adbPublicKey(kp.public as RSAPublicKey)
                    privFile.writeBytes(kp.private.encoded)
                    pubFile.writeBytes(pub)
                    Keys(kp.private, pub)
                }
                cached = keys
                return keys
            }

            /** adb's public key: its RSAPublicKey struct (little-endian words), base64, then a name. */
            private fun adbPublicKey(key: RSAPublicKey): ByteArray {
                val words = 64 // 2048 bits
                val r32 = BigInteger.ONE.shiftLeft(32)
                val n = key.modulus
                val rr = BigInteger.ONE.shiftLeft(64 * words).mod(n) // R^2 mod n, R = 2^2048
                val n0inv = n.mod(r32).modInverse(r32).negate().mod(r32) // -1 / n[0] mod 2^32
                val b = ByteBuffer.allocate(4 + 4 + 2 * 4 * words + 4).order(ByteOrder.LITTLE_ENDIAN)
                b.putInt(words).putInt(n0inv.toInt())
                var x = n
                repeat(words) {
                    b.putInt(x.mod(r32).toInt())
                    x = x.shiftRight(32)
                }
                x = rr
                repeat(words) {
                    b.putInt(x.mod(r32).toInt())
                    x = x.shiftRight(32)
                }
                b.putInt(key.publicExponent.toInt())
                val name = "ecosystem@" + Build.MODEL.replace(Regex("[^A-Za-z0-9._-]"), "_")
                return (Base64.encodeToString(b.array(), Base64.NO_WRAP) + " " + name).toByteArray()
            }
        }
    }
}
