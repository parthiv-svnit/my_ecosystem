// Runs in the direct-access helper (the `shell` user, see ShellMain), never in the app.
@file:SuppressLint("BlockedPrivateApi", "DiscouragedPrivateApi", "PrivateApi", "MissingPermission", "NewApi")

package com.example.my_ecosystem

import android.annotation.SuppressLint
import android.app.Application
import android.content.AttributionSource
import android.content.Context
import android.content.ContextWrapper
import android.content.pm.ApplicationInfo
import android.media.AudioFormat
import android.media.AudioRecord
import android.media.MediaRecorder
import android.os.Build

/**
 * The helper's sound: everything Android plays (the REMOTE_SUBMIX source),
 * recorded as the shell user, which may capture the audio output without a
 * prompt. The same approach as scrcpy; Android 11+.
 *
 * While it records, Android sends its sound to the viewer instead of the
 * phone's speaker: the phone goes quiet and its sound plays on the viewer.
 */
object ShellAudio {
    private const val SHELL = "com.android.shell"
    private const val SHELL_UID = 2000

    val supported: Boolean by lazy { Build.VERSION.SDK_INT >= 30 && AudioStream.supported() }

    /** A context that is the shell app, which holds CAPTURE_AUDIO_OUTPUT. */
    private class ShellContext(base: Context?) : ContextWrapper(base) {
        override fun getPackageName() = SHELL
        override fun getOpPackageName() = SHELL
        override fun getAttributionSource(): AttributionSource =
            AttributionSource.Builder(SHELL_UID).setPackageName(SHELL).build()
        override fun getDeviceId() = 0
        override fun getApplicationContext(): Context = this
    }

    private val context: Context by lazy { ShellContext(Workarounds.systemContext()) }
    private var filled = false

    /** A recorder of the phone's audio output; throws when this Android won't allow it. */
    fun record(): AudioRecord {
        check(supported) { "needs Android 11" }
        if (Build.VERSION.SDK_INT == 30) fillApp()
        val mask = AudioFormat.CHANNEL_IN_STEREO
        val enc = AudioFormat.ENCODING_PCM_16BIT
        val min = AudioRecord.getMinBufferSize(AudioStream.RATE, mask, enc)
        val b = AudioRecord.Builder()
            .setAudioSource(MediaRecorder.AudioSource.REMOTE_SUBMIX)
            .setAudioFormat(AudioFormat.Builder().setEncoding(enc).setSampleRate(AudioStream.RATE).setChannelMask(mask).build())
        if (min > 0) b.setBufferSizeInBytes(8 * min)
        if (Build.VERSION.SDK_INT >= 31) b.setContext(context)
        val r = b.build()
        if (r.state != AudioRecord.STATE_INITIALIZED) {
            r.release()
            throw IllegalStateException("audio capture unavailable")
        }
        return r
    }

    /**
     * Android 11 only lets the app in the foreground record. The helper shares
     * the shell app's user, so a shell activity in front for a moment is
     * enough (scrcpy's workaround).
     */
    fun start(r: AudioRecord) {
        if (Build.VERSION.SDK_INT != 30) {
            r.startRecording()
            return
        }
        ShellMain.sh("am start -a android.intent.action.MAIN -c android.intent.category.LAUNCHER " +
            "-n $SHELL/.HeapDumpActivity >/dev/null 2>&1")
        try {
            for (i in 0 until 6) {
                Thread.sleep(150)
                try {
                    r.startRecording()
                } catch (_: Exception) {
                }
                if (r.recordingState == AudioRecord.RECORDSTATE_RECORDING) return
            }
        } finally {
            ShellMain.sh("am force-stop $SHELL")
        }
    }

    /** Android 11's AudioRecord takes its identity from the process's application. */
    private fun fillApp() {
        if (filled) return
        filled = true
        val thread = Workarounds.thread ?: return
        val at = Class.forName("android.app.ActivityThread")
        try {
            val bind = Class.forName("android.app.ActivityThread\$AppBindData")
            val data = bind.getDeclaredConstructor().apply { isAccessible = true }.newInstance()
            bind.getDeclaredField("appInfo").apply { isAccessible = true }
                .set(data, ApplicationInfo().apply { packageName = SHELL })
            at.getDeclaredField("mBoundApplication").apply { isAccessible = true }.set(thread, data)
        } catch (e: Throwable) {
            ShellMain.log("audio app info: $e")
        }
        try {
            val app = Application()
            ContextWrapper::class.java.getDeclaredField("mBase").apply { isAccessible = true }.set(app, context)
            at.getDeclaredField("mInitialApplication").apply { isAccessible = true }.set(thread, app)
        } catch (e: Throwable) {
            ShellMain.log("audio app context: $e")
        }
    }
}
