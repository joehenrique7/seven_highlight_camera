package br.com.atletadovolei.seven_highlight_camera

import android.media.MediaCodec
import android.media.MediaCodecInfo
import android.media.MediaFormat
import android.media.MediaMuxer
import java.io.File
import java.nio.ByteBuffer

/**
 * Monta o MP4 de um corte. O vídeo não é recodificado (os quadros H.264 do buffer
 * vão direto para o muxer, por isso o corte sai em milissegundos); só o áudio,
 * guardado em PCM, passa por um encoder AAC aqui.
 */
internal object ClipWriter {
    private const val AUDIO_BITRATE = 128_000
    private const val TIMEOUT_US = 10_000L

    private class Sample(val data: ByteArray, val ptsUs: Long, val flags: Int)

    /** Devolve a duração em µs do arquivo escrito. */
    fun write(snapshot: ClipSnapshot, outputPath: String, rotationDegrees: Int): Long {
        val frames = snapshot.frames
        val basePts = frames.first().ptsUs
        val lastPts = frames.last().ptsUs

        val audio = if (snapshot.audio.isNotEmpty()) encodeAac(snapshot.audio, snapshot.sampleRate, basePts, lastPts) else null

        File(outputPath).parentFile?.mkdirs()
        val muxer = MediaMuxer(outputPath, MediaMuxer.OutputFormat.MUXER_OUTPUT_MPEG_4)
        try {
            muxer.setOrientationHint(rotationDegrees)
            val videoTrack = muxer.addTrack(snapshot.videoFormat)
            val audioTrack = audio?.let { muxer.addTrack(it.first) } ?: -1
            muxer.start()

            val info = MediaCodec.BufferInfo()
            val audioSamples = audio?.second.orEmpty()
            var a = 0
            // Intercalado por tempo: o MPEG4Writer agradece e o arquivo fica "streamável".
            for (frame in frames) {
                val pts = frame.ptsUs - basePts
                while (audioTrack >= 0 && a < audioSamples.size && audioSamples[a].ptsUs <= pts) {
                    writeSample(muxer, audioTrack, audioSamples[a], info)
                    a++
                }
                val flags = if (frame.isKeyFrame) MediaCodec.BUFFER_FLAG_KEY_FRAME else 0
                writeSample(muxer, videoTrack, Sample(frame.data, pts, flags), info)
            }
            while (audioTrack >= 0 && a < audioSamples.size) {
                writeSample(muxer, audioTrack, audioSamples[a], info)
                a++
            }
            muxer.stop()
        } finally {
            muxer.release()
        }
        return lastPts - basePts
    }

    private fun writeSample(muxer: MediaMuxer, track: Int, sample: Sample, info: MediaCodec.BufferInfo) {
        info.set(0, sample.data.size, sample.ptsUs, sample.flags)
        muxer.writeSampleData(track, ByteBuffer.wrap(sample.data), info)
    }

    /**
     * Codifica o PCM do período em AAC. Os tempos já saem relativos a [basePts];
     * amostras antes do primeiro quadro de vídeo são descartadas.
     */
    private fun encodeAac(chunks: List<PcmChunk>, sampleRate: Int, basePts: Long, lastPts: Long): Pair<MediaFormat, List<Sample>>? {
        val format = MediaFormat.createAudioFormat(MediaFormat.MIMETYPE_AUDIO_AAC, sampleRate, 1).apply {
            setInteger(MediaFormat.KEY_AAC_PROFILE, MediaCodecInfo.CodecProfileLevel.AACObjectLC)
            setInteger(MediaFormat.KEY_BIT_RATE, AUDIO_BITRATE)
            setInteger(MediaFormat.KEY_MAX_INPUT_SIZE, 16 * 1024)
        }
        val codec = MediaCodec.createEncoderByType(MediaFormat.MIMETYPE_AUDIO_AAC)
        val out = ArrayList<Sample>()
        var outputFormat: MediaFormat? = null
        try {
            codec.configure(format, null, null, MediaCodec.CONFIGURE_FLAG_ENCODE)
            codec.start()

            // Só o que cai dentro do vídeo, já com o tempo relativo ao primeiro quadro.
            val inputs = chunks.mapNotNull { chunk ->
                val rel = chunk.ptsUs - basePts
                val durationUs = chunk.data.size / 2 * 1_000_000L / sampleRate
                when {
                    rel + durationUs <= 0 -> null
                    rel > lastPts - basePts -> null
                    rel < 0 -> {
                        // Corta o começo do pedaço que ficou antes do vídeo.
                        val skipBytes = ((-rel) * sampleRate / 1_000_000L).toInt() * 2
                        if (skipBytes >= chunk.data.size) null else PcmChunk(chunk.data.copyOfRange(skipBytes, chunk.data.size), 0)
                    }
                    else -> PcmChunk(chunk.data, rel)
                }
            }

            val info = MediaCodec.BufferInfo()
            var inputIndex = 0
            var inputOffset = 0
            var inputDone = false
            var outputDone = false
            while (!outputDone) {
                if (!inputDone) {
                    val index = codec.dequeueInputBuffer(TIMEOUT_US)
                    if (index >= 0) {
                        val buffer = codec.getInputBuffer(index)!!
                        buffer.clear()
                        if (inputIndex >= inputs.size) {
                            codec.queueInputBuffer(index, 0, 0, 0, MediaCodec.BUFFER_FLAG_END_OF_STREAM)
                            inputDone = true
                        } else {
                            val chunk = inputs[inputIndex]
                            val size = minOf(buffer.remaining(), chunk.data.size - inputOffset)
                            buffer.put(chunk.data, inputOffset, size)
                            val pts = chunk.ptsUs + (inputOffset / 2) * 1_000_000L / sampleRate
                            codec.queueInputBuffer(index, 0, size, pts, 0)
                            inputOffset += size
                            if (inputOffset >= chunk.data.size) {
                                inputIndex++
                                inputOffset = 0
                            }
                        }
                    }
                }

                when (val index = codec.dequeueOutputBuffer(info, TIMEOUT_US)) {
                    MediaCodec.INFO_OUTPUT_FORMAT_CHANGED -> outputFormat = codec.outputFormat
                    MediaCodec.INFO_TRY_AGAIN_LATER -> Unit
                    else -> if (index >= 0) {
                        val buffer = codec.getOutputBuffer(index)!!
                        val isConfig = info.flags and MediaCodec.BUFFER_FLAG_CODEC_CONFIG != 0
                        if (!isConfig && info.size > 0) {
                            val bytes = ByteArray(info.size)
                            buffer.position(info.offset)
                            buffer.get(bytes)
                            out.add(Sample(bytes, info.presentationTimeUs, 0))
                        }
                        codec.releaseOutputBuffer(index, false)
                        if (info.flags and MediaCodec.BUFFER_FLAG_END_OF_STREAM != 0) outputDone = true
                    }
                }
            }
        } finally {
            runCatching { codec.stop() }
            codec.release()
        }
        return outputFormat?.let { Pair(it, out) }
    }
}
