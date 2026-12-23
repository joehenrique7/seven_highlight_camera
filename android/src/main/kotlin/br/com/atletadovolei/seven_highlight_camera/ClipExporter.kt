package br.com.atletadovolei.seven_highlight_camera

import android.content.Context
import android.graphics.Bitmap
import android.graphics.BitmapFactory
import android.net.Uri
import androidx.media3.common.C
import androidx.media3.common.Effect
import androidx.media3.common.MediaItem
import androidx.media3.common.MimeTypes
import androidx.media3.common.audio.AudioProcessor
import androidx.media3.common.audio.SonicAudioProcessor
import androidx.media3.effect.BitmapOverlay
import androidx.media3.effect.SpeedChangeEffect
import androidx.media3.effect.OverlayEffect
import androidx.media3.effect.Presentation
import androidx.media3.effect.StaticOverlaySettings
import androidx.media3.effect.TextureOverlay
import androidx.media3.transformer.Composition
import androidx.media3.transformer.EditedMediaItem
import androidx.media3.transformer.EditedMediaItemSequence
import androidx.media3.transformer.Effects
import androidx.media3.transformer.ExportException
import androidx.media3.transformer.ExportResult
import androidx.media3.transformer.Transformer
import com.google.common.collect.ImmutableList
import java.io.File
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.suspendCancellableCoroutine
import kotlinx.coroutines.withContext
import kotlin.coroutines.resume
import kotlin.coroutines.resumeWithException

/**
 * Acabamento do highlight com Media3 Transformer.
 *
 * A câmera lenta vira uma sequência de até três trechos do mesmo arquivo
 * (normal → lento → normal), cada um com velocidade constante. A marca d'água é
 * um efeito da composição inteira, então atravessa os três trechos.
 *
 * Escrito contra o media3 1.8.0 (a versão que o app fixa): sem
 * EditedMediaItem.Builder#setSpeed, que só chegou na 1.9.
 */
internal class ClipExporter(private val context: Context) {
    suspend fun export(request: ExportRequest): ExportedClip {
        val segments = segmentsOf(request)
        val uri = Uri.fromFile(File(request.inputPath))

        val items = segments.map { (startMs, endMs, speed) ->
            val mediaItem = MediaItem.Builder()
                .setUri(uri)
                .setClippingConfiguration(
                    MediaItem.ClippingConfiguration.Builder()
                        .setStartPositionMs(startMs)
                        .setEndPositionMs(endMs)
                        .build(),
                )
                .build()
            EditedMediaItem.Builder(mediaItem).apply {
                if (speed != 1f) {
                    // Velocidade constante no trecho: vídeo e áudio esticados juntos, tom preservado.
                    val audio = SonicAudioProcessor().apply { setSpeed(speed) }
                    setEffects(Effects(ImmutableList.of<AudioProcessor>(audio), ImmutableList.of<Effect>(SpeedChangeEffect(speed))))
                }
            }.build()
        }

        val composition = Composition.Builder(EditedMediaItemSequence.Builder(items).build())
            .apply { overlayEffect(request.overlayPngPath)?.let { setEffects(Effects(ImmutableList.of(), ImmutableList.of<Effect>(it))) } }
            .build()

        val result = run(composition, request.outputPath)

        val durationMs = if (result.durationMs != C.TIME_UNSET) result.durationMs else expectedDurationMs(segments)
        return ExportedClip(path = request.outputPath, durationMs = durationMs)
    }

    /**
     * Montagem: trechos de um ou mais arquivos em sequência, cada um com a sua
     * velocidade, encaixados ([TimelineFit.FIT]) ou recortados pelo centro
     * ([TimelineFit.FILL]) no quadro final — vertical e deitado podem se
     * misturar. O selo de cada trecho entra depois do enquadramento (o PNG já
     * vem no tamanho do quadro final); a marca d'água vale para a sequência inteira.
     */
    suspend fun exportTimeline(request: TimelineRequest): ExportedClip {
        if (request.segments.isEmpty()) throw FlutterError("export_failed", "Nada para montar.")
        val layout = if (request.fit == TimelineFit.FILL) {
            Presentation.LAYOUT_SCALE_TO_FIT_WITH_CROP
        } else {
            Presentation.LAYOUT_SCALE_TO_FIT
        }
        val presentation = Presentation.createForWidthAndHeight(request.width.toInt(), request.height.toInt(), layout)
        // O mesmo selo (REPLAY) e a marca d'água se repetem: decodifica uma vez
        // por arquivo. O overlay em si é um por trecho (cada trecho libera a
        // textura do seu), e por trecho a marca pode ficar de fora (cartão final).
        val bitmaps = mutableMapOf<String, Bitmap?>()
        fun bitmapOf(path: String) = bitmaps.getOrPut(path) { BitmapFactory.decodeFile(path) }
        val originalVolume = request.originalVolume.toFloat().coerceIn(0f, 1f)
        val watermarks = request.watermarkPngPaths.orEmpty().mapNotNull(::bitmapOf)
        // Onde cada trecho começa no vídeo final: a marca reveza no relógio do vídeo, não do trecho.
        var cursorMs = 0L

        val items = request.segments.map { segment ->
            val segmentStartMs = cursorMs
            cursorMs += outputLengthMs(segment)
            // Imagem parada pode ser um quadro só (a animação de giro do app é feita
            // de imagens de ~33 ms); trecho de vídeo menor que 100 ms é erro de conta.
            val minMs = if (segment.still) MIN_STILL_MS else 100L
            if (segment.endMs - segment.startMs < minMs) throw FlutterError("invalid_range", "Trecho inválido na montagem.")
            val uri = Uri.fromFile(File(segment.inputPath))
            val audio = mutableListOf<AudioProcessor>()
            val video = mutableListOf<Effect>()
            val builder = if (segment.still) {
                // Imagem parada pelo tempo do trecho; o áudio forçado da composição vira silêncio.
                val image = MediaItem.Builder()
                    .setUri(uri)
                    .setMimeType(MimeTypes.IMAGE_PNG)
                    .setImageDurationMs(segment.endMs - segment.startMs)
                    .build()
                EditedMediaItem.Builder(image).setFrameRate(STILL_FPS)
            } else {
                val clip = MediaItem.Builder()
                    .setUri(uri)
                    .setClippingConfiguration(
                        MediaItem.ClippingConfiguration.Builder()
                            .setStartPositionMs(segment.startMs)
                            .setEndPositionMs(segment.endMs)
                            .build(),
                    )
                    .build()
                val speed = segment.speed.toFloat().coerceIn(0.1f, 1f)
                if (speed != 1f) {
                    audio += SonicAudioProcessor().apply { setSpeed(speed) }
                    video += SpeedChangeEffect(speed)
                }
                if (originalVolume < 1f) audio += volumeProcessor(originalVolume)
                EditedMediaItem.Builder(clip)
            }
            video += presentation
            segment.zoomInMs?.takeIf { it > 0 }?.let { video += ZoomInEffect(it * 1000) }
            // O filtro vale para o lance, não para o cartão nem para selos e marca (que vêm depois).
            if (!segment.still) request.colorMatrix?.let { video += ColorMatrixEffect(it) }
            // A transição escurece (ou clareia) o quadro, não o selo nem a marca.
            val fadeIn = segment.fadeInMs ?: 0
            val fadeOut = segment.fadeOutMs ?: 0
            if (fadeIn > 0 || fadeOut > 0) {
                video += FadeEffect(
                    fadeInUs = fadeIn * 1000,
                    fadeOutUs = fadeOut * 1000,
                    lengthUs = outputLengthMs(segment) * 1000,
                    white = segment.fadeWhite == true,
                )
            }
            segment.overlayPngPath?.let(::bitmapOf)?.let { video += fullFrameOverlay(it) }
            if (segment.watermark && watermarks.isNotEmpty()) {
                video += OverlayEffect(
                    ImmutableList.of<TextureOverlay>(
                        RotatingWatermark(watermarks, request.watermarkIntervalMs * 1000, segmentStartMs * 1000),
                    ),
                )
            }
            builder.setEffects(Effects(ImmutableList.copyOf(audio), ImmutableList.copyOf(video))).build()
        }

        val totalMs = request.segments.sumOf(::outputLengthMs)
        val sequences = mutableListOf(
            EditedMediaItemSequence.Builder(items)
                // Um ângulo sem áudio (microfone negado) ou uma imagem não podem quebrar a sequência.
                .experimentalSetForceAudioTrack(true)
                .build(),
        )
        musicSequence(request, totalMs)?.let { sequences += it }
        val composition = Composition.Builder(sequences).build()

        val result = run(composition, request.outputPath)
        return ExportedClip(path = request.outputPath, durationMs = if (result.durationMs != C.TIME_UNSET) result.durationMs else totalMs)
    }

    /**
     * A música numa segunda sequência, só áudio: o Transformer mistura as duas.
     * Cortada no tamanho do vídeo, a partir de [TimelineRequest.musicStartMs],
     * com o volume pedido e fade nos últimos [MUSIC_FADE_MS].
     */
    private fun musicSequence(request: TimelineRequest, totalMs: Long): EditedMediaItemSequence? {
        val path = request.musicPath ?: return null
        val volume = request.musicVolume.toFloat().coerceIn(0f, 1f)
        if (volume == 0f) return null
        val music = MediaItem.Builder()
            .setUri(Uri.fromFile(File(path)))
            .setClippingConfiguration(
                MediaItem.ClippingConfiguration.Builder()
                    .setStartPositionMs(request.musicStartMs)
                    .setEndPositionMs(request.musicStartMs + totalMs)
                    .build(),
            )
            .build()
        val fadeMs = minOf(MUSIC_FADE_MS, totalMs / 2)
        val processors = buildList<AudioProcessor> {
            if (volume < 1f) add(volumeProcessor(volume))
            add(FadeOutAudioProcessor(totalUs = totalMs * 1000, fadeUs = fadeMs * 1000))
        }
        val item = EditedMediaItem.Builder(music)
            .setRemoveVideo(true)
            .setEffects(Effects(processors, ImmutableList.of()))
            .build()
        return EditedMediaItemSequence.Builder(item).build()
    }

    /** Quanto o trecho dura no vídeo final (o lento estica). */
    private fun outputLengthMs(segment: TimelineSegment): Long {
        val length = segment.endMs - segment.startMs
        return if (segment.still) length else (length / segment.speed.coerceIn(0.1, 1.0)).toLong()
    }

    private suspend fun run(composition: Composition, outputPath: String): ExportResult {
        File(outputPath).parentFile?.mkdirs()
        File(outputPath).delete()

        // O Transformer exige uma thread com Looper; a principal serve.
        return withContext(Dispatchers.Main) {
            suspendCancellableCoroutine<ExportResult> { cont ->
                val transformer = Transformer.Builder(context)
                    .addListener(object : Transformer.Listener {
                        override fun onCompleted(composition: Composition, exportResult: ExportResult) {
                            if (cont.isActive) cont.resume(exportResult)
                        }

                        override fun onError(composition: Composition, exportResult: ExportResult, exportException: ExportException) {
                            if (cont.isActive) {
                                cont.resumeWithException(FlutterError("export_failed", exportException.message ?: "Falha ao gerar o vídeo."))
                            }
                        }
                    })
                    .build()
                transformer.start(composition, outputPath)
                cont.invokeOnCancellation { transformer.cancel() }
            }
        }
    }

    private fun overlayEffect(pngPath: String?): OverlayEffect? {
        if (pngPath == null) return null
        return watermarkOverlay(BitmapFactory.decodeFile(pngPath) ?: return null)
    }

    private fun watermarkOverlay(bitmap: Bitmap): OverlayEffect {
        val settings = StaticOverlaySettings.Builder()
            // Canto inferior direito da marca d'água encostado perto do canto inferior direito do vídeo.
            .setOverlayFrameAnchor(1f, -1f)
            .setBackgroundFrameAnchor(0.95f, -0.93f)
            .build()
        return OverlayEffect(ImmutableList.of<TextureOverlay>(BitmapOverlay.createStaticBitmapOverlay(bitmap, settings)))
    }

    /** PNG do tamanho do quadro, centralizado: cobre o quadro inteiro. */
    private fun fullFrameOverlay(bitmap: Bitmap): OverlayEffect {
        val settings = StaticOverlaySettings.Builder().build()
        return OverlayEffect(ImmutableList.of<TextureOverlay>(BitmapOverlay.createStaticBitmapOverlay(bitmap, settings)))
    }

    companion object {
        /** Quadros por segundo do trecho de imagem parada. */
        private const val STILL_FPS = 30
        private const val MIN_STILL_MS = 30L

        /** A música sai em fade nesse trecho final. */
        private const val MUSIC_FADE_MS = 1500L

        /** (início, fim, velocidade) de cada trecho, no tempo do arquivo de entrada. */
        internal fun segmentsOf(request: ExportRequest): List<Triple<Long, Long, Float>> {
            val start = request.trimStartMs
            val end = request.trimEndMs
            if (end <= start) throw FlutterError("invalid_range", "Recorte inválido.")

            val slowStart = request.slowStartMs?.coerceIn(start, end)
            val slowEnd = request.slowEndMs?.coerceIn(start, end)
            if (slowStart == null || slowEnd == null || slowEnd - slowStart < 100) {
                return listOf(Triple(start, end, 1f))
            }
            val factor = request.slowFactor.toFloat().coerceIn(0.1f, 1f)
            return buildList {
                if (slowStart - start >= 100) add(Triple(start, slowStart, 1f))
                add(Triple(slowStart, slowEnd, factor))
                if (end - slowEnd >= 100) add(Triple(slowEnd, end, 1f))
            }
        }

        private fun expectedDurationMs(segments: List<Triple<Long, Long, Float>>): Long =
            segments.sumOf { (s, e, speed) -> ((e - s) / speed).toLong() }
    }
}
