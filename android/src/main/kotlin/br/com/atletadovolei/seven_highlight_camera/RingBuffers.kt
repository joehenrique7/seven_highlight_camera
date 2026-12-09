package br.com.atletadovolei.seven_highlight_camera

import android.media.MediaFormat

/** Um quadro H.264 já comprimido, como saiu do encoder. */
internal class EncodedFrame(val data: ByteArray, val ptsUs: Long, val isKeyFrame: Boolean)

/** Um trecho de áudio PCM 16-bit; [ptsUs] é o instante da primeira amostra. */
internal class PcmChunk(val data: ByteArray, val ptsUs: Long)

/** O que um corte precisa para virar arquivo: quadros desde um quadro-chave + áudio do período. */
internal class ClipSnapshot(
    val videoFormat: MediaFormat,
    val frames: List<EncodedFrame>,
    val audio: List<PcmChunk>,
    val sampleRate: Int,
)

/**
 * Guarda só os últimos segundos de vídeo comprimido (e o PCM correspondente).
 *
 * O vídeo é cortado sempre num quadro-chave: o encoder gera um por segundo, então
 * o buffer segura até ~1s a mais que o pedido para que o início do corte seja
 * decodificável. Tudo sob um lock só — escrita vem de duas threads (encoder e
 * microfone) e a leitura do corte de uma terceira.
 */
internal class HighlightRingBuffer(@Volatile var keepUs: Long) {
    private val lock = Any()
    private val frames = ArrayDeque<EncodedFrame>()
    private val audio = ArrayDeque<PcmChunk>()

    fun addFrame(frame: EncodedFrame) = synchronized(lock) {
        frames.addLast(frame)
        if (frame.isKeyFrame) trimVideo(frame.ptsUs)
    }

    fun addAudio(chunk: PcmChunk) = synchronized(lock) {
        audio.addLast(chunk)
        // Margem de 2s sobre o vídeo: o corte de áudio segue o primeiro quadro, que pode ser mais antigo.
        val cutoff = chunk.ptsUs - keepUs - 2_000_000
        while (audio.isNotEmpty() && audio.first().ptsUs < cutoff) audio.removeFirst()
    }

    fun newestPtsUs(): Long? = synchronized(lock) { frames.lastOrNull()?.ptsUs }

    fun bufferedUs(): Long = synchronized(lock) {
        if (frames.isEmpty()) 0 else frames.last().ptsUs - frames.first().ptsUs
    }

    fun clear() = synchronized(lock) {
        frames.clear()
        audio.clear()
    }

    /**
     * Quadros de [startUs] a [endUs], começando no último quadro-chave anterior a
     * [startUs] (ou no primeiro disponível, se o buffer ainda não tem tanto).
     */
    fun slice(startUs: Long, endUs: Long): Pair<List<EncodedFrame>, List<PcmChunk>> = synchronized(lock) {
        var firstIndex = -1
        frames.forEachIndexed { i, f ->
            if (f.isKeyFrame && (f.ptsUs <= startUs || firstIndex == -1)) firstIndex = i
        }
        if (firstIndex == -1) return@synchronized Pair(emptyList(), emptyList())

        val video = ArrayList<EncodedFrame>()
        for (i in firstIndex until frames.size) {
            val f = frames[i]
            if (f.ptsUs > endUs) break
            video.add(f)
        }
        if (video.isEmpty()) return@synchronized Pair(emptyList(), emptyList())

        val from = video.first().ptsUs
        val to = video.last().ptsUs
        val pcm = audio.filter { it.ptsUs in (from - 100_000)..to }
        Pair(video, pcm)
    }

    /** Descarta grupos de quadros (GOPs) inteiros que já ficaram velhos demais. */
    private fun trimVideo(newestUs: Long) {
        val cutoff = newestUs - keepUs
        while (true) {
            // Próximo quadro-chave depois do primeiro: se ele mesmo já é velho, o GOP inteiro sai.
            var nextKey = -1
            for (i in 1 until frames.size) {
                if (frames[i].isKeyFrame) {
                    nextKey = i
                    break
                }
            }
            if (nextKey == -1 || frames[nextKey].ptsUs > cutoff) return
            repeat(nextKey) { frames.removeFirst() }
        }
    }
}
