package br.com.atletadovolei.seven_highlight_camera

import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertTrue

class HighlightRingBufferTest {
    /** 30fps, quadro-chave a cada segundo, por [seconds] segundos. */
    private fun fill(buffer: HighlightRingBuffer, seconds: Int) {
        for (i in 0 until seconds * 30) {
            buffer.addFrame(EncodedFrame(ByteArray(1), i * 1_000_000L / 30, isKeyFrame = i % 30 == 0))
        }
    }

    @Test
    fun `guarda ao menos o tempo pedido e no máximo dois GOPs a mais`() {
        val buffer = HighlightRingBuffer(keepUs = 5_000_000)
        fill(buffer, 20)
        val buffered = buffer.bufferedUs()
        // Um GOP de margem (para o corte começar em quadro-chave) + o que entrou desde o último quadro-chave.
        assertTrue(buffered in 5_000_000L..7_000_000L, "bufferizado: $buffered")
    }

    @Test
    fun `corte começa no quadro-chave anterior ao início pedido`() {
        val buffer = HighlightRingBuffer(keepUs = 15_000_000)
        fill(buffer, 20)
        val (frames, _) = buffer.slice(startUs = 10_500_000, endUs = 15_000_000)
        assertTrue(frames.first().isKeyFrame)
        assertEquals(10_000_000L, frames.first().ptsUs)
        assertTrue(frames.last().ptsUs <= 15_000_000)
    }

    @Test
    fun `buffer mais curto que o pedido devolve o que tem, a partir do primeiro quadro-chave`() {
        val buffer = HighlightRingBuffer(keepUs = 15_000_000)
        fill(buffer, 3)
        val (frames, _) = buffer.slice(startUs = -10_000_000, endUs = 3_000_000)
        assertEquals(0L, frames.first().ptsUs)
        assertEquals(90, frames.size)
    }

    @Test
    fun `áudio acompanha o intervalo do vídeo`() {
        val buffer = HighlightRingBuffer(keepUs = 15_000_000)
        fill(buffer, 10)
        for (i in 0 until 100) buffer.addAudio(PcmChunk(ByteArray(2), i * 100_000L))
        val (frames, audio) = buffer.slice(startUs = 5_000_000, endUs = 8_000_000)
        assertTrue(audio.isNotEmpty())
        assertTrue(audio.first().ptsUs >= frames.first().ptsUs - 100_000)
        assertTrue(audio.last().ptsUs <= frames.last().ptsUs)
    }
}
