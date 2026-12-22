package com.joylada.panelist

import android.content.Context
import android.os.Handler
import android.os.Looper
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.embedding.engine.dart.DartExecutor
import io.flutter.plugin.common.MethodChannel
import java.util.concurrent.ConcurrentHashMap
import kotlin.coroutines.resume
import kotlin.coroutines.resumeWithException
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.suspendCancellableCoroutine
import kotlinx.coroutines.withContext
import kotlinx.coroutines.withTimeout

/**
 * The one Flutter engine of the process. The activity draws it, and background jobs start it
 * without a view, so both share a single Dart download engine.
 */
class AppEngine private constructor(context: Context) {
    val flutter = FlutterEngine(context)
    private val main = Handler(Looper.getMainLooper())
    private val ready = CompletableDeferred<Unit>()
    private val adapter = MethodChannel(flutter.dartExecutor.binaryMessenger, "panelist/adapter")
    val bridge = PlatformBridge(context, this)

    /** Batches the user cancelled; a stopped job for one of them must not be rescheduled. */
    val cancelledBatches: MutableSet<String> = ConcurrentHashMap.newKeySet()

    init {
        MethodChannel(flutter.dartExecutor.binaryMessenger, "panelist/platform").setMethodCallHandler(bridge)
        flutter.dartExecutor.executeDartEntrypoint(DartExecutor.DartEntrypoint.createDefault())
    }

    fun markReady() {
        ready.complete(Unit)
    }

    /** Calls into Dart and suspends until it answers. */
    suspend fun call(method: String, arguments: Map<String, Any?>): Any? {
        withTimeout(READY_TIMEOUT_MS) { ready.await() }
        return withContext(Dispatchers.Main) {
            suspendCancellableCoroutine { continuation ->
                adapter.invokeMethod(method, arguments, object : MethodChannel.Result {
                    override fun success(result: Any?) {
                        if (continuation.isActive) continuation.resume(result)
                    }
                    override fun error(code: String, message: String?, details: Any?) {
                        if (continuation.isActive) continuation.resumeWithException(IllegalStateException(message ?: code))
                    }
                    override fun notImplemented() = error("not-implemented", method, null)
                })
            }
        }
    }

    /** Fire-and-forget notice. */
    fun post(method: String, arguments: Map<String, Any?>) {
        main.post { adapter.invokeMethod(method, arguments) }
    }

    companion object {
        private const val READY_TIMEOUT_MS = 30_000L
        private var instance: AppEngine? = null

        /** Main thread only. */
        fun get(context: Context): AppEngine =
            instance ?: AppEngine(context.applicationContext).also { instance = it }
    }
}
