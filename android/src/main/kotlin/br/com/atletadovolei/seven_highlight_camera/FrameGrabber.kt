package br.com.atletadovolei.seven_highlight_camera

import android.graphics.Bitmap
import android.media.MediaMetadataRetriever
import android.os.Build
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.withContext
import java.io.File
import java.io.FileOutputStream

/**
 * O quadro exato de um instante do vídeo, gravado em JPEG — o app congela a
 * imagem com ele (a transição de giro). [MediaMetadataRetriever.OPTION_CLOSEST]
 * decodifica até o quadro pedido (não o quadro-chave), e o retriever já
 * devolve o bitmap girado pela rotação do arquivo.
 */
internal object FrameGrabber {
    suspend fun frame(request: FrameRequest): String = withContext(Dispatchers.IO) {
        val retriever = MediaMetadataRetriever()
        try {
            retriever.setDataSource(request.inputPath)
            // O fim exato do arquivo não tem quadro: recua um pouco do último instante.
            val durationMs = retriever.extractMetadata(MediaMetadataRetriever.METADATA_KEY_DURATION)?.toLongOrNull()
            val lastMs = if (durationMs != null) maxOf(durationMs - 30, 0) else Long.MAX_VALUE
            val timeUs = request.timeMs.coerceIn(0, lastMs) * 1000
            val maxSide = request.maxSide.toInt()
            val bitmap: Bitmap = (
                if (maxSide > 0 && Build.VERSION.SDK_INT >= Build.VERSION_CODES.O_MR1) {
                    retriever.getScaledFrameAtTime(timeUs, MediaMetadataRetriever.OPTION_CLOSEST, maxSide, maxSide)
                } else {
                    retriever.getFrameAtTime(timeUs, MediaMetadataRetriever.OPTION_CLOSEST)
                }
                ) ?: throw FlutterError("frame_failed", "Não foi possível ler o quadro do vídeo.")
            val out = File(request.outputPath)
            out.parentFile?.mkdirs()
            FileOutputStream(out).use { bitmap.compress(Bitmap.CompressFormat.JPEG, 92, it) }
            bitmap.recycle()
            request.outputPath
        } catch (e: FlutterError) {
            throw e
        } catch (e: Exception) {
            throw FlutterError("frame_failed", "Não foi possível ler o quadro do vídeo.", e.message)
        } finally {
            retriever.release()
        }
    }
}
