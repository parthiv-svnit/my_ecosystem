package com.example.my_ecosystem

import android.Manifest
import android.app.Activity
import android.app.Notification
import android.app.NotificationManager
import android.app.PendingIntent
import android.content.ComponentName
import android.content.Context
import android.content.Intent
import android.content.pm.PackageManager
import android.net.Uri
import android.net.wifi.WifiManager
import android.os.BatteryManager
import android.os.Build
import android.os.Environment
import android.os.Handler
import android.os.Looper
import android.os.PowerManager
import android.provider.Settings
import android.view.WindowManager
import android.webkit.MimeTypeMap
import io.flutter.embedding.engine.plugins.FlutterPlugin
import io.flutter.embedding.engine.plugins.activity.ActivityAware
import io.flutter.embedding.engine.plugins.activity.ActivityPluginBinding
import io.flutter.plugin.common.EventChannel
import io.flutter.plugin.common.MethodChannel
import io.flutter.view.TextureRegistry
import java.io.File

/** Dart <-> native bridge: `ecosystem/native` (service, screen host,
 *  permissions, share sheet) and `ecosystem/h264` (hardware video decoder). */
class EcosystemPlugin : FlutterPlugin, ActivityAware {
    private lateinit var context: Context
    private lateinit var textures: TextureRegistry
    private var activity: Activity? = null
    private var native: MethodChannel? = null
    private var h264: MethodChannel? = null
    private var receiver: H264Receiver? = null
    private var h264Events: EventChannel.EventSink? = null
    private var multicast: WifiManager.MulticastLock? = null
    private val main = Handler(Looper.getMainLooper())

    override fun onAttachedToEngine(binding: FlutterPlugin.FlutterPluginBinding) {
        context = binding.applicationContext
        textures = binding.textureRegistry
        instance = this
        Shared.channels(context)
        val messenger = binding.binaryMessenger

        EventChannel(messenger, "ecosystem/native/events").setStreamHandler(object : EventChannel.StreamHandler {
            override fun onListen(arguments: Any?, sink: EventChannel.EventSink) { events = sink }
            override fun onCancel(arguments: Any?) { events = null }
        })
        EventChannel(messenger, "ecosystem/h264/events").setStreamHandler(object : EventChannel.StreamHandler {
            override fun onListen(arguments: Any?, sink: EventChannel.EventSink) { h264Events = sink }
            override fun onCancel(arguments: Any?) { h264Events = null }
        })

        native = MethodChannel(messenger, "ecosystem/native").apply {
            setMethodCallHandler { call, result ->
                try {
                    result.success(handleNative(call.method, call.arguments))
                } catch (e: Exception) {
                    result.error("native", e.message, null)
                }
            }
        }
        h264 = MethodChannel(messenger, "ecosystem/h264").apply {
            setMethodCallHandler { call, result ->
                when (call.method) {
                    "start" -> {
                        receiver?.stop()
                        val host = call.argument<String>("host")
                        val port = call.argument<Int>("port")
                        val hello = call.argument<String>("hello")
                        if (host == null || port == null || hello == null) {
                            result.error("args", "host, port and hello are required", null)
                        } else {
                            val producer = textures.createSurfaceProducer()
                            val r = H264Receiver(producer, host, port, hello) { ev -> main.post { h264Events?.success(ev) } }
                            receiver = r
                            r.appContext = context
                            r.start()
                            result.success(producer.id())
                        }
                    }
                    "stop" -> { receiver?.stop(); receiver = null; result.success(null) }
                    "send" -> { receiver?.sendLine(call.arguments as String); result.success(null) }
                    "requestKeyframe" -> { receiver?.requestKeyframe(force = true); result.success(null) }
                    else -> result.notImplemented()
                }
            }
        }
    }

    override fun onDetachedFromEngine(binding: FlutterPlugin.FlutterPluginBinding) {
        receiver?.stop()
        receiver = null
        native?.setMethodCallHandler(null)
        h264?.setMethodCallHandler(null)
        if (instance == this) instance = null
    }

    override fun onAttachedToActivity(binding: ActivityPluginBinding) { activity = binding.activity }
    override fun onDetachedFromActivityForConfigChanges() { activity = null }
    override fun onReattachedToActivityForConfigChanges(binding: ActivityPluginBinding) { activity = binding.activity }
    override fun onDetachedFromActivity() { activity = null }

    private fun startActivity(i: Intent) {
        val a = activity
        if (a != null) a.startActivity(i) else context.startActivity(i.addFlags(Intent.FLAG_ACTIVITY_NEW_TASK))
    }

    /** Battery charge in percent, or -1 when unknown. */
    private fun batteryLevel(): Int = try {
        context.getSystemService(BatteryManager::class.java).getIntProperty(BatteryManager.BATTERY_PROPERTY_CAPACITY)
    } catch (_: Exception) {
        -1
    }

    private fun charging(): Boolean = try {
        context.getSystemService(BatteryManager::class.java).isCharging
    } catch (_: Exception) {
        false
    }

    private fun allFiles(): Boolean =
        if (Build.VERSION.SDK_INT >= 30) Environment.isExternalStorageManager()
        else context.checkSelfPermission(Manifest.permission.WRITE_EXTERNAL_STORAGE) == PackageManager.PERMISSION_GRANTED

    private fun accessibilityOn(): Boolean {
        if (InputService.instance != null) return true
        val enabled = Settings.Secure.getString(context.contentResolver, Settings.Secure.ENABLED_ACCESSIBILITY_SERVICES) ?: return false
        val me = ComponentName(context, InputService::class.java).flattenToString()
        return enabled.split(':').any { it.equals(me, ignoreCase = true) }
    }

    private fun handleNative(method: String, args: Any?): Any? {
        when (method) {
            "info" -> return mapOf(
                "model" to Build.MODEL,
                "manufacturer" to Build.MANUFACTURER.replaceFirstChar { it.uppercase() },
                "sdk" to Build.VERSION.SDK_INT,
                "downloads" to Environment.getExternalStoragePublicDirectory(Environment.DIRECTORY_DOWNLOADS).absolutePath,
                "files" to context.filesDir.absolutePath,
            )
            "startService" -> NodeService.start(context)
            "stopService" -> NodeService.stop(context)
            "hostStart" -> {
                var port = 0
                // socket work off the main thread (StrictMode)
                kotlin.concurrent.thread { port = ScreenHost.start(context) }.join()
                return mapOf("port" to port, "token" to ScreenHost.token)
            }
            "hostStatus" -> {
                val direct = ShellLink.status()
                return mapOf(
                    "accessibility" to accessibilityOn(),
                    "projection" to Projection.active,
                    "allFiles" to allFiles(),
                    "direct" to (direct != null),
                    "directInput" to (direct?.optBoolean("inject") ?: false),
                    "directDark" to (direct?.optBoolean("panel") ?: false),
                    "autoConsent" to Projection.autoConsent(context),
                    "overlay" to Overlay.canUse(context),
                    "battery" to context.getSystemService(PowerManager::class.java).isIgnoringBatteryOptimizations(context.packageName),
                    // shown on paired devices' cards for this phone
                    "batteryLevel" to batteryLevel(),
                    "charging" to charging(),
                )
            }
            "setAllowControl" -> ShellLink.setAllowControl(context, args == true)
            "directStop" -> kotlin.concurrent.thread { ShellLink.quit(context) }
            "openAccessibilitySettings" -> startActivity(Intent(Settings.ACTION_ACCESSIBILITY_SETTINGS))
            "allFilesAccess" -> return allFiles()
            "requestAllFilesAccess" -> {
                if (Build.VERSION.SDK_INT >= 30) {
                    try {
                        startActivity(Intent(Settings.ACTION_MANAGE_APP_ALL_FILES_ACCESS_PERMISSION, Uri.parse("package:${context.packageName}")))
                    } catch (_: Exception) {
                        startActivity(Intent(Settings.ACTION_MANAGE_ALL_FILES_ACCESS_PERMISSION))
                    }
                } else {
                    activity?.requestPermissions(
                        arrayOf(Manifest.permission.READ_EXTERNAL_STORAGE, Manifest.permission.WRITE_EXTERNAL_STORAGE), 11,
                    )
                }
            }
            "notificationsAllowed" -> return if (Build.VERSION.SDK_INT >= 33)
                context.checkSelfPermission(Manifest.permission.POST_NOTIFICATIONS) == PackageManager.PERMISSION_GRANTED else true
            "requestNotifications" -> if (Build.VERSION.SDK_INT >= 33) {
                activity?.requestPermissions(arrayOf(Manifest.permission.POST_NOTIFICATIONS), 12)
            }
            "batteryUnrestricted" -> return context.getSystemService(PowerManager::class.java)
                .isIgnoringBatteryOptimizations(context.packageName)
            "requestBatteryUnrestricted" -> {
                @Suppress("BatteryLife")
                startActivity(Intent(Settings.ACTION_REQUEST_IGNORE_BATTERY_OPTIMIZATIONS, Uri.parse("package:${context.packageName}")))
            }
            "requestScreenCapture" -> {
                Projection.requested = 0
                Projection.requestConsent(context, "Ecosystem")
            }
            "stopScreenCapture" -> {
                context.startService(Intent(context, NodeService::class.java).setAction(NodeService.ACTION_STOP_CAPTURE))
            }
            "takeSharedFiles" -> {
                val p = Shared.pending
                Shared.pending = emptyList()
                return p
            }
            "openFile" -> openFile((args as Map<*, *>)["path"] as String, folder = false)
            "openFolder" -> openFile((args as Map<*, *>)["path"] as String, folder = true)
            "keepScreenOn" -> {
                val on = args == true
                activity?.window?.let { w ->
                    if (on) w.addFlags(WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON)
                    else w.clearFlags(WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON)
                }
            }
            "multicastLock" -> {
                if (args == true) {
                    if (multicast == null) {
                        val wm = context.applicationContext.getSystemService(WifiManager::class.java)
                        multicast = wm.createMulticastLock("ecosystem-discovery").apply {
                            setReferenceCounted(false)
                            acquire()
                        }
                    }
                } else {
                    multicast?.release()
                    multicast = null
                }
            }
            "notify" -> {
                val m = args as Map<*, *>
                val open = PendingIntent.getActivity(
                    context, 3, Intent(context, MainActivity::class.java).addFlags(Intent.FLAG_ACTIVITY_NEW_TASK),
                    PendingIntent.FLAG_IMMUTABLE,
                )
                val b = if (Build.VERSION.SDK_INT >= 26) Notification.Builder(context, Shared.CH_ALERTS) else
                    @Suppress("DEPRECATION") Notification.Builder(context)
                val n = b.setContentTitle(m["title"] as String).setContentText(m["text"] as String)
                    .setSmallIcon(R.drawable.ic_stat_ecosystem).setContentIntent(open).setAutoCancel(true).build()
                context.getSystemService(NotificationManager::class.java).notify((System.currentTimeMillis() % 100000).toInt(), n)
            }
            else -> throw IllegalArgumentException("unknown method $method")
        }
        return null
    }

    private fun openFile(path: String, folder: Boolean) {
        val f = File(path)
        val uri = androidx.core.content.FileProvider.getUriForFile(context, "${context.packageName}.files", f)
        val intent = Intent(Intent.ACTION_VIEW).addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION or Intent.FLAG_ACTIVITY_NEW_TASK)
        if (folder) {
            intent.setDataAndType(uri, "resource/folder")
        } else {
            val ext = f.extension.lowercase()
            intent.setDataAndType(uri, MimeTypeMap.getSingleton().getMimeTypeFromExtension(ext) ?: "*/*")
        }
        try {
            startActivity(Intent.createChooser(intent, "Open with").addFlags(Intent.FLAG_ACTIVITY_NEW_TASK))
        } catch (_: Exception) {
        }
    }

    companion object {
        @Volatile
        var instance: EcosystemPlugin? = null
        @Volatile
        private var events: EventChannel.EventSink? = null
        private val mainHandler = Handler(Looper.getMainLooper())

        fun emit(ev: Map<String, Any?>) {
            mainHandler.post { events?.success(ev) }
        }
    }
}
