package br.com.atletadovolei.seven_highlight_camera

import android.annotation.SuppressLint
import android.content.Context
import android.hardware.camera2.CameraCaptureSession
import android.hardware.camera2.CameraCharacteristics
import android.hardware.camera2.CameraDevice
import android.hardware.camera2.CameraManager
import android.hardware.camera2.CameraMetadata
import android.hardware.camera2.CaptureRequest as Camera2Request
import android.media.AudioFormat
import android.media.AudioRecord
import android.media.AudioTimestamp
import android.media.MediaCodec
import android.media.MediaCodecInfo
import android.media.MediaFormat
import android.media.MediaRecorder
import android.os.Handler
import android.os.HandlerThread
import android.os.SystemClock
import android.util.Log
import android.util.Range
import android.util.Size
import android.view.Surface
import io.flutter.view.TextureRegistry
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.delay
import kotlinx.coroutines.suspendCancellableCoroutine
import kotlinx.coroutines.withContext
import kotlin.coroutines.resume
import kotlin.coroutines.resumeWithException
import kotlin.math.abs

/**
 * Uma sessão de gravação contínua: Camera2 entrega cada quadro a duas superfícies
 * — o preview do Flutter e a entrada de um encoder H.264 — e o encoder despeja no
 * [HighlightRingBuffer]. Nada vai para o disco até alguém pedir um corte.
 */
internal class HighlightRecorder(
    private val context: Context,
    private val textures: TextureRegistry,
    private val onError: (code: String, message: String) -> Unit,
) {
    private val cameraThread = HandlerThread("HighlightCamera").apply { start() }
    private val cameraHandler = Handler(cameraThread.looper)
    private val encoderThread = HandlerThread("HighlightEncoder").apply { start() }
    private val encoderHandler = Handler(encoderThread.looper)

    private var device: CameraDevice? = null
    private var session: CameraCaptureSession? = null
    private var producer: TextureRegistry.SurfaceProducer? = null
    private var encoder: MediaCodec? = null
    private var encoderSurface: Surface? = null
    private var audioRecord: AudioRecord? = null
    private var audioThread: Thread? = null
    @Volatile private var running = false
    @Volatile private var audioActive = false

    private var videoFormat: MediaFormat? = null
    private var buffer = HighlightRingBuffer(0)
    private var rotationDegrees = 0
    private var fps = 30

    /** Relógio dos carimbos dos quadros: o declarado pela câmera, conferido no 1º quadro. */
    @Volatile private var frameClock = FrameClock(declaredRealtime = false)

    val isOpen: Boolean get() = running

    @SuppressLint("MissingPermission") // a permissão é pedida pelo app antes de abrir
    suspend fun open(config: CameraConfig): CameraSession {
        close()
        val manager = context.getSystemService(Context.CAMERA_SERVICE) as CameraManager
        val wantedFacing = if (config.lens == CameraLens.FRONT) CameraMetadata.LENS_FACING_FRONT else CameraMetadata.LENS_FACING_BACK
        val cameraId = manager.cameraIdList.firstOrNull {
            manager.getCameraCharacteristics(it).get(CameraCharacteristics.LENS_FACING) == wantedFacing
        } ?: throw FlutterError("no_camera", "Nenhuma câmera ${config.lens.name.lowercase()} disponível.")

        val chars = manager.getCameraCharacteristics(cameraId)
        val map = chars.get(CameraCharacteristics.SCALER_STREAM_CONFIGURATION_MAP)
            ?: throw FlutterError("no_camera", "Câmera sem configurações de stream.")
        frameClock = FrameClock(
            declaredRealtime = chars.get(CameraCharacteristics.SENSOR_INFO_TIMESTAMP_SOURCE) ==
                CameraMetadata.SENSOR_INFO_TIMESTAMP_SOURCE_REALTIME,
        )

        val (size, chosenFps) = chooseSizeAndFps(map, chars, config)
        fps = chosenFps
        rotationDegrees = computeRotation(chars, config)
        buffer = HighlightRingBuffer(config.bufferSeconds * 1_000_000L)

        // Preview do Flutter.
        val surfaceProducer = textures.createSurfaceProducer().also { producer = it }
        surfaceProducer.setSize(size.width, size.height)
        surfaceProducer.setCallback(object : TextureRegistry.SurfaceProducer.Callback {
            override fun onSurfaceCreated() = Unit
            override fun onSurfaceDestroyed() {
                // App foi para segundo plano com Impeller: a superfície morreu, a sessão não serve mais.
                if (running) onError("interrupted", "A câmera foi interrompida.")
            }
        })

        startEncoder(size, config.videoBitrate.toInt(), chosenFps)
        if (config.enableAudio) startAudio()

        val camera = openCamera(manager, cameraId)
        device = camera
        val targets = listOf(surfaceProducer.surface, encoderSurface!!)
        val captureSession = createSession(camera, targets)
        session = captureSession

        val request = camera.createCaptureRequest(CameraDevice.TEMPLATE_RECORD).apply {
            targets.forEach { addTarget(it) }
            set(Camera2Request.CONTROL_AE_TARGET_FPS_RANGE, Range(chosenFps, chosenFps))
            set(Camera2Request.CONTROL_MODE, CameraMetadata.CONTROL_MODE_AUTO)
            set(Camera2Request.CONTROL_AF_MODE, CameraMetadata.CONTROL_AF_MODE_CONTINUOUS_VIDEO)
            val stab = chars.get(CameraCharacteristics.CONTROL_AVAILABLE_VIDEO_STABILIZATION_MODES)
            if (stab?.contains(CameraMetadata.CONTROL_VIDEO_STABILIZATION_MODE_ON) == true) {
                set(Camera2Request.CONTROL_VIDEO_STABILIZATION_MODE, CameraMetadata.CONTROL_VIDEO_STABILIZATION_MODE_ON)
            }
        }.build()
        captureSession.setRepeatingRequest(request, null, cameraHandler)
        running = true

        val quarterTurns = rotationDegrees / 90
        return CameraSession(
            textureId = surfaceProducer.id(),
            previewWidth = size.width.toLong(),
            previewHeight = size.height.toLong(),
            previewQuarterTurns = quarterTurns.toLong(),
            fps = chosenFps.toLong(),
        )
    }

    fun setBufferSeconds(seconds: Long) {
        buffer.keepUs = seconds * 1_000_000L
    }

    fun bufferedMs(): Long = buffer.bufferedUs() / 1000

    suspend fun capture(request: CaptureRequest): CapturedClip = withContext(Dispatchers.IO) {
        val format = videoFormat ?: throw FlutterError("not_ready", "A câmera ainda está iniciando.")
        if (!running) throw FlutterError("closed", "A câmera não está aberta.")

        // Relógio de parede -> relógio dos quadros.
        val offsetUs = System.currentTimeMillis() * 1000 - clockNowUs()
        val endPts = request.endEpochMs * 1000 - offsetUs
        val startPts = endPts - request.durationMs * 1000

        // Fim no futuro: espera os quadros chegarem (com folga para o encoder).
        val deadline = SystemClock.elapsedRealtime() + maxOf(0L, (endPts - clockNowUs()) / 1000) + 3000
        while ((buffer.newestPtsUs() ?: Long.MIN_VALUE) < endPts && SystemClock.elapsedRealtime() < deadline && running) {
            delay(30)
        }

        val (frames, audio) = buffer.slice(startPts, endPts)
        if (frames.size < 2) throw FlutterError("empty_buffer", "Ainda não há vídeo suficiente para o corte.")

        val durationUs = ClipWriter.write(ClipSnapshot(format, frames, audio, SAMPLE_RATE), request.outputPath, rotationDegrees)
        val format0 = format.getInteger(MediaFormat.KEY_WIDTH)
        val format1 = format.getInteger(MediaFormat.KEY_HEIGHT)
        val rotated = rotationDegrees % 180 != 0
        CapturedClip(
            path = request.outputPath,
            durationMs = durationUs / 1000,
            width = (if (rotated) format1 else format0).toLong(),
            height = (if (rotated) format0 else format1).toLong(),
            fps = fps.toLong(),
            startEpochMs = (frames.first().ptsUs + offsetUs) / 1000,
        )
    }

    fun close() {
        running = false
        runCatching { session?.stopRepeating() }
        runCatching { session?.close() }
        session = null
        runCatching { device?.close() }
        device = null

        audioActive = false
        runCatching { audioRecord?.stop() } // destrava o read() bloqueado
        audioThread?.let { runCatching { it.join(500) } }
        audioThread = null
        audioRecord?.release()
        audioRecord = null

        runCatching { encoder?.stop() }
        runCatching { encoder?.release() }
        encoder = null
        encoderSurface?.release()
        encoderSurface = null
        videoFormat = null

        producer?.release()
        producer = null
        buffer.clear()
    }

    fun dispose() {
        close()
        cameraThread.quitSafely()
        encoderThread.quitSafely()
    }

    // --- encoder ---------------------------------------------------------

    private fun startEncoder(size: Size, bitrate: Int, fps: Int) {
        val format = MediaFormat.createVideoFormat(MediaFormat.MIMETYPE_VIDEO_AVC, size.width, size.height).apply {
            setInteger(MediaFormat.KEY_COLOR_FORMAT, MediaCodecInfo.CodecCapabilities.COLOR_FormatSurface)
            setInteger(MediaFormat.KEY_BIT_RATE, bitrate)
            setInteger(MediaFormat.KEY_FRAME_RATE, fps)
            // Um quadro-chave por segundo: é a "resolução" de onde um corte pode começar.
            setInteger(MediaFormat.KEY_I_FRAME_INTERVAL, 1)
        }
        val codec = MediaCodec.createEncoderByType(MediaFormat.MIMETYPE_VIDEO_AVC)
        codec.setCallback(object : MediaCodec.Callback() {
            override fun onInputBufferAvailable(codec: MediaCodec, index: Int) = Unit

            override fun onOutputBufferAvailable(codec: MediaCodec, index: Int, info: MediaCodec.BufferInfo) {
                try {
                    val isConfig = info.flags and MediaCodec.BUFFER_FLAG_CODEC_CONFIG != 0
                    if (!isConfig && info.size > 0) {
                        val out = codec.getOutputBuffer(index) ?: return
                        val bytes = ByteArray(info.size)
                        out.position(info.offset)
                        out.get(bytes)
                        val key = info.flags and MediaCodec.BUFFER_FLAG_KEY_FRAME != 0
                        val clock = frameClock
                        if (clock.onFrame(info.presentationTimeUs, System.nanoTime() / 1000, SystemClock.elapsedRealtimeNanos() / 1000)) {
                            Log.i(TAG, "Relógio dos quadros: ${clock.source}")
                        }
                        buffer.addFrame(EncodedFrame(bytes, info.presentationTimeUs, key))
                    }
                    codec.releaseOutputBuffer(index, false)
                } catch (_: IllegalStateException) {
                    // encoder sendo fechado
                }
            }

            override fun onError(codec: MediaCodec, e: MediaCodec.CodecException) {
                if (running) onError("encoder", e.message ?: "Falha no encoder de vídeo.")
            }

            override fun onOutputFormatChanged(codec: MediaCodec, format: MediaFormat) {
                videoFormat = format // traz csd-0/csd-1 (SPS/PPS), necessários no MP4
            }
        }, encoderHandler)
        codec.configure(format, null, null, MediaCodec.CONFIGURE_FLAG_ENCODE)
        encoderSurface = codec.createInputSurface()
        codec.start()
        encoder = codec
    }

    // --- áudio -----------------------------------------------------------

    @SuppressLint("MissingPermission")
    private fun startAudio() {
        val minSize = AudioRecord.getMinBufferSize(SAMPLE_RATE, AudioFormat.CHANNEL_IN_MONO, AudioFormat.ENCODING_PCM_16BIT)
        if (minSize <= 0) return
        val record = runCatching {
            AudioRecord(MediaRecorder.AudioSource.CAMCORDER, SAMPLE_RATE, AudioFormat.CHANNEL_IN_MONO, AudioFormat.ENCODING_PCM_16BIT, maxOf(minSize, CHUNK_BYTES * 4))
        }.getOrNull() ?: return
        if (record.state != AudioRecord.STATE_INITIALIZED) {
            record.release()
            return // sem microfone (ou sem permissão): grava só vídeo
        }
        audioRecord = record
        audioActive = true
        record.startRecording()
        audioThread = Thread({
            val ts = AudioTimestamp()
            var framesRead = 0L
            while (audioActive) {
                val chunk = ByteArray(CHUNK_BYTES)
                val read = record.read(chunk, 0, chunk.size)
                if (read <= 0) continue
                // Antes do 1º quadro o relógio dos carimbos ainda não é certo: um pedaço
                // carimbado no relógio errado travaria a limpeza do áudio no buffer.
                if (!frameClock.calibrated) {
                    framesRead += read / 2
                    continue
                }
                val samples = read / 2
                // Instante da 1ª amostra do pedaço, pelo carimbo do hardware quando há.
                val ptsUs = if (record.getTimestamp(ts, AudioTimestamp.TIMEBASE_MONOTONIC) == AudioRecord.SUCCESS) {
                    val monoNs = ts.nanoTime + (framesRead - ts.framePosition) * 1_000_000_000L / SAMPLE_RATE
                    monotonicToClockUs(monoNs)
                } else {
                    clockNowUs() - samples * 1_000_000L / SAMPLE_RATE
                }
                framesRead += samples
                buffer.addAudio(PcmChunk(if (read == chunk.size) chunk else chunk.copyOf(read), ptsUs))
            }
        }, "HighlightAudio").apply { start() }
    }

    // --- relógio ---------------------------------------------------------

    /** "Agora" no mesmo relógio que carimba os quadros da câmera. */
    private fun clockNowUs(): Long =
        frameClock.nowUs(System.nanoTime() / 1000, SystemClock.elapsedRealtimeNanos() / 1000)

    private fun monotonicToClockUs(monoNs: Long): Long =
        frameClock.fromMonotonicUs(monoNs / 1000, System.nanoTime() / 1000, SystemClock.elapsedRealtimeNanos() / 1000)

    // --- câmera ----------------------------------------------------------

    @SuppressLint("MissingPermission")
    private suspend fun openCamera(manager: CameraManager, id: String): CameraDevice =
        suspendCancellableCoroutine { cont ->
            manager.openCamera(id, object : CameraDevice.StateCallback() {
                override fun onOpened(camera: CameraDevice) {
                    if (cont.isActive) cont.resume(camera) else camera.close()
                }

                override fun onDisconnected(camera: CameraDevice) {
                    camera.close()
                    if (cont.isActive) {
                        cont.resumeWithException(FlutterError("camera_in_use", "A câmera está sendo usada por outro app."))
                    } else if (running) {
                        onError("interrupted", "A câmera foi desconectada.")
                    }
                }

                override fun onError(camera: CameraDevice, error: Int) {
                    camera.close()
                    if (cont.isActive) {
                        cont.resumeWithException(FlutterError("camera_error", "Erro ao abrir a câmera ($error)."))
                    } else if (running) {
                        onError("camera_error", "Erro na câmera ($error).")
                    }
                }
            }, cameraHandler)
        }

    @Suppress("DEPRECATION") // SessionConfiguration exige API 28; o minSdk é 24
    private suspend fun createSession(camera: CameraDevice, targets: List<Surface>): CameraCaptureSession {
        val result = CompletableDeferred<CameraCaptureSession>()
        camera.createCaptureSession(targets, object : CameraCaptureSession.StateCallback() {
            override fun onConfigured(session: CameraCaptureSession) {
                result.complete(session)
            }

            override fun onConfigureFailed(session: CameraCaptureSession) {
                result.completeExceptionally(FlutterError("session_failed", "O aparelho não suporta esta configuração de câmera."))
            }
        }, cameraHandler)
        return result.await()
    }

    /**
     * Tamanho mais próximo do pedido que o encoder e o preview aceitam, e o fps
     * mais alto até o alvo que o sensor sustenta nesse tamanho (60 se der, senão 30).
     */
    private fun chooseSizeAndFps(
        map: android.hardware.camera2.params.StreamConfigurationMap,
        chars: CameraCharacteristics,
        config: CameraConfig,
    ): Pair<Size, Int> {
        val codecSizes = map.getOutputSizes(MediaCodec::class.java)?.toSet().orEmpty()
        val candidates = map.getOutputSizes(android.graphics.SurfaceTexture::class.java)
            ?.filter { it in codecSizes && it.width <= 3840 }
            .orEmpty()
        if (candidates.isEmpty()) throw FlutterError("no_size", "Nenhum tamanho de vídeo compatível.")

        val ranges = chars.get(CameraCharacteristics.CONTROL_AE_AVAILABLE_TARGET_FPS_RANGES).orEmpty()
        val targetArea = config.targetWidth * config.targetHeight
        val targetRatio = config.targetWidth.toDouble() / config.targetHeight

        fun supportsFps(size: Size, fps: Int): Boolean {
            val minDuration = map.getOutputMinFrameDuration(MediaCodec::class.java, size)
            return (minDuration == 0L || minDuration <= 1_000_000_000L / fps) &&
                ranges.any { it.lower == fps && it.upper == fps }
        }

        fun pick(fps: Int): Size? = candidates
            .filter { supportsFps(it, fps) }
            .minByOrNull { abs(it.width * it.height - targetArea) + abs(it.width.toDouble() / it.height - targetRatio) * 1_000_000 }

        val target = config.targetFps.toInt()
        for (fps in listOf(target, 30).distinct()) {
            pick(fps)?.let { return Pair(it, fps) }
        }
        val fallbackFps = ranges.filter { it.lower == it.upper }.maxOfOrNull { it.upper } ?: 30
        val size = candidates.minBy { abs(it.width * it.height - targetArea) }
        return Pair(size, fallbackFps)
    }

    /**
     * Quanto o quadro do sensor precisa girar para ficar em pé na orientação
     * travada da gravação. Vale para o preview e para a indicação de rotação do MP4.
     */
    private fun computeRotation(chars: CameraCharacteristics, config: CameraConfig): Int {
        val sensor = chars.get(CameraCharacteristics.SENSOR_ORIENTATION) ?: 90
        // Paisagem = aparelho girado 90° no sentido anti-horário (landscapeLeft);
        // paisagem à direita, 90° no horário.
        val device = when (config.orientation) {
            CaptureOrientation.LANDSCAPE -> 90
            CaptureOrientation.LANDSCAPE_RIGHT -> 270
            else -> 0
        }
        val front = config.lens == CameraLens.FRONT
        return if (front) (sensor + device) % 360 else (sensor - device + 360) % 360
    }

    companion object {
        const val SAMPLE_RATE = 48_000
        private const val CHUNK_BYTES = 4096 // ~43ms de áudio mono 16-bit
        private const val TAG = "SevenHighlightCamera"
    }
}
