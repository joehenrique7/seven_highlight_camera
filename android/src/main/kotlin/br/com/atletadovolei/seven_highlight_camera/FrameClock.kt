package br.com.atletadovolei.seven_highlight_camera

/**
 * Em que relógio o encoder carimba os quadros.
 *
 * A câmera declara a origem em `SENSOR_INFO_TIMESTAMP_SOURCE` (REALTIME =
 * elapsedRealtime; UNKNOWN = em geral o monotônico), mas há aparelho que declara
 * uma e entrega outra (visto num Galaxy A12). A diferença entre os dois relógios é
 * o tempo que o aparelho passou dormindo — horas —, e com ela o corte pedia um
 * instante muito depois do quadro mais novo e saía com menos de 1 s.
 *
 * Então a declaração é só o palpite inicial: no primeiro quadro que sai do encoder
 * mede-se com qual relógio o carimbo bate (o quadro chega dezenas de ms depois de
 * capturado). Se não bater com nenhum, o carimbo é tratado como relógio próprio,
 * deslocado do monotônico, e o deslocamento é refinado a cada quadro.
 *
 * Todos os tempos em µs.
 */
internal class FrameClock(declaredRealtime: Boolean) {
    enum class Source { MONOTONIC, REALTIME, FOREIGN }

    @Volatile var source: Source = if (declaredRealtime) Source.REALTIME else Source.MONOTONIC
        private set

    /** Já viu um quadro e sabe o relógio de verdade. Antes disso vale a declaração. */
    @Volatile var calibrated = false
        private set

    /** Só em [Source.FOREIGN]: carimbo − monotônico. */
    @Volatile private var foreignOffsetUs = Long.MIN_VALUE

    /**
     * Chamado para cada quadro que sai do encoder, com os dois relógios lidos na
     * chegada. Devolve true no quadro que calibrou (para registrar no log).
     */
    fun onFrame(ptsUs: Long, monoNowUs: Long, realtimeNowUs: Long): Boolean {
        if (!calibrated) {
            val lagMono = monoNowUs - ptsUs
            val lagReal = realtimeNowUs - ptsUs
            val monoFits = lagMono in MIN_LAG_US..MAX_LAG_US
            val realFits = lagReal in MIN_LAG_US..MAX_LAG_US
            source = when {
                // Os dois batem quando o aparelho não dormiu desde o boot: fica a declaração.
                monoFits && realFits -> source
                monoFits -> Source.MONOTONIC
                realFits -> Source.REALTIME
                else -> Source.FOREIGN
            }
            calibrated = true
            if (source == Source.FOREIGN) foreignOffsetUs = ptsUs - monoNowUs
            return true
        }
        if (source == Source.FOREIGN) {
            // O quadro chega sempre depois de capturado, então carimbo − agora fica
            // abaixo do deslocamento real; o maior visto é o mais próximo dele.
            val candidate = ptsUs - monoNowUs
            if (candidate > foreignOffsetUs) foreignOffsetUs = candidate
        }
        return false
    }

    /** "Agora" no relógio dos quadros. */
    fun nowUs(monoNowUs: Long, realtimeNowUs: Long): Long = when (source) {
        Source.MONOTONIC -> monoNowUs
        Source.REALTIME -> realtimeNowUs
        Source.FOREIGN -> monoNowUs + foreignOffsetUs
    }

    /** Converte um instante do relógio monotônico (o do áudio) para o dos quadros. */
    fun fromMonotonicUs(monoUs: Long, monoNowUs: Long, realtimeNowUs: Long): Long = when (source) {
        Source.MONOTONIC -> monoUs
        Source.REALTIME -> monoUs + (realtimeNowUs - monoNowUs)
        Source.FOREIGN -> monoUs + foreignOffsetUs
    }

    private companion object {
        /** Folga para relógios lidos em momentos ligeiramente diferentes. */
        const val MIN_LAG_US = -200_000L

        /** Quadro que chega mais de 2 s depois de capturado não é atraso, é outro relógio. */
        const val MAX_LAG_US = 2_000_000L
    }
}
