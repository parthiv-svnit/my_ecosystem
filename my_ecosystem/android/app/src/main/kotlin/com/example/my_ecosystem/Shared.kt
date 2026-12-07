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

/** Files shared *to* Ecosystem from other apps (share sheet), and notifications. */
object Shared {
    @Volatile
    var pending: List<String> = emptyList()

    const val CH_SERVICE = "ecosystem_service"
    const val CH_ALERTS = "ecosystem_alerts"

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
    }

    fun handleIntent(activity: Activity, intent: Intent?) {
        if (intent == null) return
        val uris = mutableListOf<Uri>()
        when (intent.action) {
            Intent.ACTION_SEND -> uriExtra(intent)?.let { uris.add(it) }
            Intent.ACTION_SEND_MULTIPLE -> uriListExtra(intent)?.let { uris.addAll(it) }
            else -> return
        }
        if (uris.isEmpty()) return
        intent.action = null // handle once
        val ctx = activity.applicationContext
        thread(name = "ecosystem-share") {
            val paths = uris.mapNotNull { resolve(ctx, it) }
            pending = paths
            EcosystemPlugin.emit(mapOf("event" to "shared_files", "paths" to paths))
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
