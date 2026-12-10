package br.com.atletadovolei.seven_highlight_camera

import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertFalse
import kotlin.test.assertTrue

class FrameClockTest {
    /** Aparelho que dormiu 3 h desde o boot: elapsedRealtime à frente do monotônico. */
    private val mono = 50_000_000_000L
    private val slept = 3L * 3600 * 1_000_000
    private val real = mono + slept

    @Test
    fun `declara REALTIME mas carimba no monotônico (Galaxy A12)`() {
        val clock = FrameClock(declaredRealtime = true)
        assertTrue(clock.onFrame(ptsUs = mono - 40_000, monoNowUs = mono, realtimeNowUs = real))
        assertEquals(FrameClock.Source.MONOTONIC, clock.source)
        assertEquals(mono, clock.nowUs(mono, real))
    }

    @Test
    fun `declara UNKNOWN mas carimba em elapsedRealtime`() {
        val clock = FrameClock(declaredRealtime = false)
        clock.onFrame(ptsUs = real - 40_000, monoNowUs = mono, realtimeNowUs = real)
        assertEquals(FrameClock.Source.REALTIME, clock.source)
        assertEquals(real, clock.nowUs(mono, real))
        // Áudio carimbado no monotônico vai para o relógio dos quadros.
        assertEquals(real - 10_000, clock.fromMonotonicUs(mono - 10_000, mono, real))
    }

    @Test
    fun `os dois relógios batem e fica a declaração`() {
        val clock = FrameClock(declaredRealtime = true)
        clock.onFrame(ptsUs = mono - 40_000, monoNowUs = mono, realtimeNowUs = mono + 5_000)
        assertEquals(FrameClock.Source.REALTIME, clock.source)
    }

    @Test
    fun `carimbo em relógio próprio tem o deslocamento refinado pelo quadro mais rápido`() {
        val clock = FrameClock(declaredRealtime = false)
        val offset = 777_000_000L // carimbo − monotônico
        clock.onFrame(ptsUs = mono + offset - 80_000, monoNowUs = mono, realtimeNowUs = real)
        assertEquals(FrameClock.Source.FOREIGN, clock.source)
        // Quadro seguinte chegou com só 10 ms de atraso: o deslocamento se aproxima do real.
        assertFalse(clock.onFrame(ptsUs = mono + offset + 23_333 - 10_000, monoNowUs = mono + 23_333, realtimeNowUs = real + 23_333))
        assertEquals(mono + offset - 10_000, clock.nowUs(mono, real))
    }

    @Test
    fun `antes do primeiro quadro vale a declaração`() {
        val clock = FrameClock(declaredRealtime = true)
        assertFalse(clock.calibrated)
        assertEquals(real, clock.nowUs(mono, real))
    }
}
