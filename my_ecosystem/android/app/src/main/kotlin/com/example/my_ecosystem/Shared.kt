package com.example.my_ecosystem

import android.app.Activity
import android.app.NotificationChannel
import android.app.NotificationManager
import android.content.Context
import android.content.Intent
import android.net.Uri
import android.os.Build
import android.provider.MediaStore
import android.provider.OpenableColumns
import java.io.File
import java.io.FileOutputStream
import kotlin.concurrent.thread

/** Files and text shared *to* Ecosystem from other apps (share sheet), and notifications. */
object Shared {
    @Volatile
    var pending: List<String> = emptyList()

    /** A link or text shared from another app (a browser's or a chat's Share). */
    @Volatile
    var pendingText: String? = null

    /** Hands what was shared to the app once: the files, or else the text. */
    fun take(): Map<String, Any?> {
        val r = mapOf("paths" to pending, "text" to pendingText)
        pending = emptyList()
        pendingText = null
        return r
    }

    const val CH_SERVICE = "ecosystem_service"
    const val CH_ALERTS = "ecosystem_alerts"
    const val CH_FIND = "ecosystem_find"

    fun channels(context: Context) {
        if (Build.VERSION.SDK_INT < 26) return
        val nm = context.getSystemService(NotificationManager::class.java)
        nm.createNotificationChannel(
            NotificationChannel(CH_SERVICE, "Running in background (can be turned off)", NotificationManager.IMPORTANCE_MIN).apply {
                description = "Keeps Ecosystem reachable by your paired devices"
                setShowBadge(false)
            },
        )
        nm.createNotificationChannel(
            NotificationChannel(CH_ALERTS, "Transfers and requests", NotificationManager.IMPORTANCE_HIGH).apply {
                description = "Received files, screen sharing requests"
            },
        )
        nm.createNotificationChannel(
            NotificationChannel(CH_FIND, "Find this phone", NotificationManager.IMPORTANCE_HIGH).apply {
                description = "Shown while a paired device locates this phone or uses its camera or microphone"
                lockscreenVisibility = android.app.Notification.VISIBILITY_PUBLIC
            },
        )
    }

    fun handleIntent(activity: Activity, intent: Intent?) {
        if (intent == null) return
        val uris = mutableListOf<Uri>()
        when (intent.action) {
            Intent.ACTION_SEND -> uriExtra(intent)?.let { uris.add(it) }
            Intent.ACTION_SEND_MULTIPLE -> uriListExtra(intent)?.let { uris.addAll(it) }
            else -> return
        }
        intent.action = null // handle once
        if (uris.isEmpty()) {
            // No file: a link or some text. It goes to the other device's clipboard.
            val text = (intent.getCharSequenceExtra(Intent.EXTRA_TEXT) ?: intent.getStringExtra(Intent.EXTRA_SUBJECT))
                ?.toString()?.trim()
            if (text.isNullOrEmpty()) return
            pendingText = text
            pending = emptyList()
            EcosystemPlugin.emit(mapOf("event" to "shared"))
            return
        }
        val ctx = activity.applicationContext
        thread(name = "ecosystem-share") {
            val paths = uris.mapNotNull { resolve(ctx, it) }
            pending = paths
            pendingText = null
            EcosystemPlugin.emit(mapOf("event" to "shared"))
        }
    }

    @Suppress("DEPRECATION")
    private fun uriExtra(i: Intent): Uri? =
        if (Build.VERSION.SDK_INT >= 33) i.getParcelableExtra(Intent.EXTRA_STREAM, Uri::class.java)
        else i.getParcelableExtra(Intent.EXTRA_STREAM)

    @Suppress("DEPRECATION")
    private fun uriListExtra(i: Intent): List<Uri>? =
        if (Build.VERSION.SDK_INT >= 33) i.getParcelableArrayListExtra(Intent.EXTRA_STREAM, Uri::class.java)
        else i.getParcelableArrayListExtra(Intent.EXTRA_STREAM)

    /** A readable file path for a shared URI: the real file when we may read it
     *  directly (no copy, so even huge videos are instant), else a cache copy. */
    private fun resolve(ctx: Context, uri: Uri): String? {
        if (uri.scheme == "file") return uri.path
        try {
            ctx.contentResolver.query(uri, arrayOf(MediaStore.MediaColumns.DATA), null, null, null)?.use { c ->
                if (c.moveToFirst()) {
                    val idx = c.getColumnIndex(MediaStore.MediaColumns.DATA)
                    if (idx >= 0) {
                        val p = c.getString(idx)
                        if (p != null && File(p).canRead()) return p
                    }
                }
            }
        } catch (_: Exception) {
        }
        return try {
            var name = "shared_file"
            ctx.contentResolver.query(uri, null, null, null, null)?.use { c ->
                val i = c.getColumnIndex(OpenableColumns.DISPLAY_NAME)
                if (i >= 0 && c.moveToFirst()) name = c.getString(i) ?: name
            }
            val dir = File(ctx.cacheDir, "shared/${System.nanoTime()}").apply { mkdirs() }
            val out = File(dir, name.replace('/', '_'))
            ctx.contentResolver.openInputStream(uri)?.use { input ->
                FileOutputStream(out).use { input.copyTo(it, 1 shl 20) }
            } ?: return null
            out.absolutePath
        } catch (_: Exception) {
            null
        }
    }
}
