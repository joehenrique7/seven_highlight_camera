package br.com.atletadovolei.seven_highlight_camera

import android.app.Activity
import android.view.WindowManager
import io.flutter.embedding.engine.plugins.FlutterPlugin
import io.flutter.embedding.engine.plugins.activity.ActivityAware
import io.flutter.embedding.engine.plugins.activity.ActivityPluginBinding
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.launch

/** Ponte Pigeon -> [HighlightRecorder]. */
class SevenHighlightCameraPlugin : FlutterPlugin, ActivityAware, HighlightCameraHostApi {
    private var recorder: HighlightRecorder? = null
    private var events: HighlightCameraEventsApi? = null
    private var exporter: ClipExporter? = null
    private var context: android.content.Context? = null
    private var activity: Activity? = null

    override fun onAttachedToEngine(binding: FlutterPlugin.FlutterPluginBinding) {
        val eventsApi = HighlightCameraEventsApi(binding.binaryMessenger)
        events = eventsApi
        context = binding.applicationContext
        exporter = ClipExporter(binding.applicationContext)
        recorder = HighlightRecorder(binding.applicationContext, binding.textureRegistry) { code, message ->
            CoroutineScope(Dispatchers.Main).launch { runCatching { eventsApi.onError(code, message) } }
        }
        HighlightCameraHostApi.setUp(binding.binaryMessenger, this)
    }

    override fun onDetachedFromEngine(binding: FlutterPlugin.FlutterPluginBinding) {
        HighlightCameraHostApi.setUp(binding.binaryMessenger, null)
        recorder?.dispose()
        recorder = null
        events = null
        exporter = null
        context = null
    }

    private fun requireRecorder() = recorder ?: throw FlutterError("detached", "Plugin desconectado.")

    // Com o celular no tripé, a tela não pode apagar: a câmera pararia junto.
    override suspend fun open(config: CameraConfig): CameraSession =
        requireRecorder().open(config).also { keepScreenOn(true) }

    override suspend fun close() {
        recorder?.close()
        keepScreenOn(false)
    }

    private fun keepScreenOn(on: Boolean) {
        val window = activity?.window ?: return
        if (on) window.addFlags(WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON) else window.clearFlags(WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON)
    }

    override fun onAttachedToActivity(binding: ActivityPluginBinding) {
        activity = binding.activity
    }

    override fun onDetachedFromActivityForConfigChanges() {
        activity = null
    }

    override fun onReattachedToActivityForConfigChanges(binding: ActivityPluginBinding) {
        activity = binding.activity
    }

    override fun onDetachedFromActivity() {
        activity = null
    }

    override fun setBufferSeconds(seconds: Long) = requireRecorder().setBufferSeconds(seconds)

    override fun bufferedMs(): Long = recorder?.bufferedMs() ?: 0

    override suspend fun capture(request: CaptureRequest): CapturedClip = requireRecorder().capture(request)

    override suspend fun export(request: ExportRequest): ExportedClip =
        (exporter ?: throw FlutterError("detached", "Plugin desconectado.")).export(request)

    override suspend fun exportTimeline(request: TimelineRequest): ExportedClip =
        (exporter ?: throw FlutterError("detached", "Plugin desconectado.")).exportTimeline(request)

    override suspend fun frameAt(request: FrameRequest): String = FrameGrabber.frame(request)

    override suspend fun saveToGallery(path: String, album: String) =
        GallerySaver.save(context ?: throw FlutterError("detached", "Plugin desconectado."), path, album)

    // No Android o Dart escuta as teclas de volume pelo HardwareKeyboard.
    override fun setHardwareTriggerEnabled(enabled: Boolean) = Unit

    /** Apple Watch é só iOS; Wear OS ainda não tem app. */
    override fun setWatchLinkEnabled(enabled: Boolean) = Unit

    override fun updateWatchState(state: WatchState) = Unit

    /** ROTATION_90 = aparelho girado no sentido anti-horário; ROTATION_270, no horário. */
    override fun currentOrientation(): CaptureOrientation {
        val activity = activity ?: return CaptureOrientation.PORTRAIT
        val rotation = if (android.os.Build.VERSION.SDK_INT >= android.os.Build.VERSION_CODES.R) {
            activity.display?.rotation
        } else {
            @Suppress("DEPRECATION")
            activity.windowManager.defaultDisplay.rotation
        }
        return when (rotation) {
            android.view.Surface.ROTATION_90 -> CaptureOrientation.LANDSCAPE
            android.view.Surface.ROTATION_270 -> CaptureOrientation.LANDSCAPE_RIGHT
            else -> CaptureOrientation.PORTRAIT
        }
    }
}
