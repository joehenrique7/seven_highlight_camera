package br.com.atletadovolei.seven_highlight_camera

import android.graphics.Bitmap
import androidx.media3.common.C
import androidx.media3.common.audio.AudioProcessor
import androidx.media3.common.audio.BaseAudioProcessor
import androidx.media3.common.audio.ChannelMixingAudioProcessor
import androidx.media3.common.audio.ChannelMixingMatrix
import android.graphics.Matrix
import androidx.media3.effect.BitmapOverlay
import androidx.media3.effect.MatrixTransformation
import androidx.media3.effect.RgbMatrix
import java.nio.ByteBuffer
import java.nio.ByteOrder

/**
 * Filtro de cor a partir da matriz 4x5 do `ColorFilter.matrix` do Flutter
 * (linha a linha, deslocamento em 0..255).
 *
 * O Media3 aplica `uRgbMatrix * vec4(rgb, 1)` sobre cores de 0 a 1 (ver
 * fragment_shader_transformation_*.glsl): a 4ª coluna da mat4 é o
 * deslocamento. A matriz do GL é por coluna (column-major).
 */
internal class ColorMatrixEffect(flutterMatrix: List<Double>) : RgbMatrix {
    private val matrix = FloatArray(16).also { m ->
        require(flutterMatrix.size == 20) { "A matriz de cor precisa de 20 valores." }
        for (row in 0..2) {
            for (col in 0..2) m[col * 4 + row] = flutterMatrix[row * 5 + col].toFloat()
            m[12 + row] = (flutterMatrix[row * 5 + 4] / 255.0).toFloat()
        }
        m[15] = 1f
    }

    override fun getMatrix(presentationTimeUs: Long, useHdr: Boolean): FloatArray = matrix
}

/** Volume constante (0..1) para áudio mono ou estéreo, mantendo os canais. */
internal fun volumeProcessor(volume: Float): AudioProcessor = ChannelMixingAudioProcessor().apply {
    putChannelMixingMatrix(ChannelMixingMatrix.create(1, 1).scaleBy(volume))
    putChannelMixingMatrix(ChannelMixingMatrix.create(2, 2).scaleBy(volume))
}

/**
 * Baixa o volume até zero nos últimos [fadeUs] de um áudio de [totalUs]: a
 * música sai em fade no fim do vídeo em vez de cortar seca. Só PCM 16 bits (o
 * formato do pipeline do Transformer); outro formato passa sem mexer.
 */
internal class FadeOutAudioProcessor(private val totalUs: Long, private val fadeUs: Long) : BaseAudioProcessor() {
    private var framesDone = 0L

    override fun onConfigure(inputAudioFormat: AudioProcessor.AudioFormat): AudioProcessor.AudioFormat =
        if (inputAudioFormat.encoding == C.ENCODING_PCM_16BIT) inputAudioFormat else AudioProcessor.AudioFormat.NOT_SET

    override fun queueInput(inputBuffer: ByteBuffer) {
        val format = inputAudioFormat
        val remaining = inputBuffer.remaining()
        if (remaining == 0) return
        val output = replaceOutputBuffer(remaining)
        val channels = format.channelCount
        val fadeStartUs = totalUs - fadeUs
        val samples = inputBuffer.order(ByteOrder.nativeOrder())
        while (samples.remaining() >= 2 * channels) {
            val timeUs = framesDone * 1_000_000L / format.sampleRate
            val gain = when {
                timeUs <= fadeStartUs -> 1f
                timeUs >= totalUs -> 0f
                else -> (totalUs - timeUs).toFloat() / fadeUs
            }
            repeat(channels) { output.putShort((samples.short * gain).toInt().toShort()) }
            framesDone++
        }
        output.flip()
    }

    override fun onFlush() {
        framesDone = 0
    }

    override fun onReset() {
        framesDone = 0
    }
}

/**
 * Fade de transição de um trecho: entra saindo do preto (ou do branco) em
 * [fadeInUs] e sai indo para ele nos últimos [fadeOutUs] de [lengthUs].
 *
 * Os tempos são do vídeo final (depois do `SpeedChangeEffect`). O efeito não
 * depende de onde o trecho cai na sequência: a origem é o primeiro quadro que
 * ele desenha (o Media3 só pede a matriz quadro a quadro, em ordem).
 */
internal class FadeEffect(
    private val fadeInUs: Long,
    private val fadeOutUs: Long,
    private val lengthUs: Long,
    private val white: Boolean,
) : RgbMatrix {
    private var firstUs = C.TIME_UNSET
    private val matrix = FloatArray(16)

    override fun getMatrix(presentationTimeUs: Long, useHdr: Boolean): FloatArray {
        if (firstUs == C.TIME_UNSET) firstUs = presentationTimeUs
        val t = presentationTimeUs - firstUs
        var k = 1f
        if (fadeInUs > 0) k = minOf(k, t.toFloat() / fadeInUs)
        if (fadeOutUs > 0) k = minOf(k, (lengthUs - t).toFloat() / fadeOutUs)
        k = k.coerceIn(0f, 1f)
        val rest = if (white) 1f - k else 0f
        // Por coluna: diagonal k, deslocamento na 4ª coluna (ver ColorMatrixEffect).
        matrix.fill(0f)
        matrix[0] = k
        matrix[5] = k
        matrix[10] = k
        matrix[12] = rest
        matrix[13] = rest
        matrix[14] = rest
        matrix[15] = 1f
        return matrix
    }
}

/**
 * Zoom de entrada de um trecho: começa ampliado em [ZOOM_FROM], pelo centro, e
 * desacelera até o quadro normal em [zoomInUs]. Vai depois do `Presentation`,
 * então amplia o quadro final (as bordas saem pelo corte). Mesma origem de
 * tempo do [FadeEffect].
 */
internal class ZoomInEffect(private val zoomInUs: Long) : MatrixTransformation {
    private var firstUs = C.TIME_UNSET
    private val matrix = Matrix()

    override fun getMatrix(presentationTimeUs: Long): Matrix {
        if (firstUs == C.TIME_UNSET) firstUs = presentationTimeUs
        val p = ((presentationTimeUs - firstUs).toFloat() / zoomInUs).coerceIn(0f, 1f)
        val remaining = 1f - p
        val eased = 1f - remaining * remaining * remaining
        val scale = 1f + (ZOOM_FROM - 1f) * (1f - eased)
        matrix.setScale(scale, scale)
        return matrix
    }

    companion object {
        /** O mesmo do iOS (`Transition.zoomFrom`) e da prévia no app. */
        const val ZOOM_FROM = 1.2f
    }
}

/**
 * Marca d'água da montagem: PNGs do tamanho do quadro, revezando a cada
 * [intervalUs] do vídeo final (o @ que troca de lugar). Cada trecho tem o seu
 * overlay; [startUs] é onde o trecho começa no vídeo, para a troca seguir o
 * relógio do vídeo inteiro. Como no [FadeEffect], a origem do trecho é o
 * primeiro quadro que ele desenha.
 *
 * O `BitmapOverlay` só reenvia a textura quando o bitmap devolvido muda.
 */
internal class RotatingWatermark(
    private val bitmaps: List<Bitmap>,
    private val intervalUs: Long,
    private val startUs: Long,
) : BitmapOverlay() {
    private var firstUs = C.TIME_UNSET

    override fun getBitmap(presentationTimeUs: Long): Bitmap {
        if (bitmaps.size == 1 || intervalUs <= 0) return bitmaps[0]
        if (firstUs == C.TIME_UNSET) firstUs = presentationTimeUs
        val videoUs = startUs + (presentationTimeUs - firstUs).coerceAtLeast(0)
        return bitmaps[((videoUs / intervalUs) % bitmaps.size).toInt()]
    }
}
