package com.example.my_ecosystem

import android.content.Context
import android.content.Intent
import android.os.Bundle
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.embedding.engine.FlutterEngineCache
import io.flutter.embedding.engine.dart.DartExecutor

/** One Flutter engine for the whole process: the UI attaches to it, and the
 *  background service keeps it (and the Dart node: discovery, transfers,
 *  remote access) alive while the app is closed. */
object EngineHolder {
    private const val ID = "ecosystem_main"

    @Synchronized
    fun ensure(context: Context): FlutterEngine {
        FlutterEngineCache.getInstance().get(ID)?.let { return it }
        val engine = FlutterEngine(context.applicationContext)
        engine.plugins.add(EcosystemPlugin())
        engine.dartExecutor.executeDartEntrypoint(DartExecutor.DartEntrypoint.createDefault())
        FlutterEngineCache.getInstance().put(ID, engine)
        return engine
    }
}

class MainActivity : FlutterActivity() {
    override fun provideFlutterEngine(context: Context): FlutterEngine = EngineHolder.ensure(context)

    override fun shouldDestroyEngineWithHost(): Boolean = false

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        Shared.handleIntent(this, intent)
    }

    override fun onNewIntent(intent: Intent) {
        super.onNewIntent(intent)
        setIntent(intent)
        Shared.handleIntent(this, intent)
    }

    override fun onResume() {
        super.onResume()
        visible = true
        // The engine may have been started by the background service before this
        // activity existed; make sure Flutter knows it is visible and draws again.
        flutterEngine?.lifecycleChannel?.appIsResumed()
        // In front, Android lets the service take the types "Find this phone" needs later.
        NodeService.instance?.refreshTypes()
    }

    override fun onRequestPermissionsResult(requestCode: Int, permissions: Array<out String>, grantResults: IntArray) {
        super.onRequestPermissionsResult(requestCode, permissions, grantResults)
        NodeService.instance?.refreshTypes()
        EcosystemPlugin.emit(mapOf("event" to "permissions"))
    }

    override fun onPause() {
        visible = false
        super.onPause()
    }

    companion object {
        @Volatile
        var visible = false
    }
}
