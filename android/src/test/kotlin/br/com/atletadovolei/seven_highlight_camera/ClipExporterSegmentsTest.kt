package br.com.atletadovolei.seven_highlight_camera

import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertFailsWith

class ClipExporterSegmentsTest {
    private fun request(start: Long, end: Long, slowStart: Long? = null, slowEnd: Long? = null) =
        ExportRequest("in.mp4", "out.mp4", start, end, slowStart, slowEnd, 0.5, null)

    @Test
    fun `sem câmera lenta é um trecho só`() {
        assertEquals(listOf(Triple(1000L, 9000L, 1f)), ClipExporter.segmentsOf(request(1000, 9000)))
    }

    @Test
    fun `lento no meio vira normal, lento, normal`() {
        assertEquals(
            listOf(Triple(0L, 6000L, 1f), Triple(6000L, 8000L, 0.5f), Triple(8000L, 10000L, 1f)),
            ClipExporter.segmentsOf(request(0, 10000, 6000, 8000)),
        )
    }

    @Test
    fun `lento até o fim não cria trecho vazio`() {
        assertEquals(
            listOf(Triple(0L, 7000L, 1f), Triple(7000L, 10000L, 0.5f)),
            ClipExporter.segmentsOf(request(0, 10000, 7000, 12000)),
        )
    }

    @Test
    fun `lento fora do recorte é ignorado`() {
        assertEquals(listOf(Triple(2000L, 5000L, 1f)), ClipExporter.segmentsOf(request(2000, 5000, 6000, 8000)))
    }

    @Test
    fun `recorte invertido é recusado`() {
        assertFailsWith<FlutterError> { ClipExporter.segmentsOf(request(5000, 2000)) }
    }
}
