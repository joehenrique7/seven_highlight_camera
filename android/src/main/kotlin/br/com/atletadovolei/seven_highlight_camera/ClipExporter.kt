package br.com.atletadovolei.seven_highlight_camera

import android.content.Context
import android.graphics.BitmapFactory
import android.net.Uri
import androidx.media3.common.C
import androidx.media3.common.Effect
import androidx.media3.common.MediaItem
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
     * Replay multiângulo: os clipes em sequência, cada um encaixado no quadro
     * final sem cortar (Presentation com LAYOUT_SCALE_TO_FIT) — vertical e
     * deitado podem se misturar. A marca d'água vale para a sequência inteira.
     */
    suspend fun exportReplay(request: ReplayRequest): ExportedClip {
        val presentation = Presentation.createForWidthAndHeight(
            request.width.toInt(),
            request.height.toInt(),
            Presentation.LAYOUT_SCALE_TO_FIT,
        )
        val items = request.inputPaths.map { path ->
            EditedMediaItem.Builder(MediaItem.fromUri(Uri.fromFile(File(path))))
                .setEffects(Effects(ImmutableList.of(), ImmutableList.of<Effect>(presentation)))
                .build()
        }
        if (items.isEmpty()) throw FlutterError("export_failed", "Nenhum ângulo para juntar.")

        val composition = Composition.Builder(EditedMediaItemSequence.Builder(items).build())
            // Um ângulo sem áudio (microfone negado) não pode quebrar a sequência.
            .experimentalSetForceAudioTrack(true)
            .apply { overlayEffect(request.overlayPngPath)?.let { setEffects(Effects(ImmutableList.of(), ImmutableList.of<Effect>(it))) } }
            .build()

        val result = run(composition, request.outputPath)
        return ExportedClip(path = request.outputPath, durationMs = if (result.durationMs != C.TIME_UNSET) result.durationMs else 0L)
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
        val bitmap = BitmapFactory.decodeFile(pngPath) ?: return null
        val settings = StaticOverlaySettings.Builder()
            // Canto inferior direito da marca d'água encostado perto do canto inferior direito do vídeo.
            .setOverlayFrameAnchor(1f, -1f)
            .setBackgroundFrameAnchor(0.95f, -0.93f)
            .build()
        return OverlayEffect(ImmutableList.of<TextureOverlay>(BitmapOverlay.createStaticBitmapOverlay(bitmap, settings)))
    }

    companion object {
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
