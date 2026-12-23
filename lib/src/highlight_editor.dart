import 'package:flutter/services.dart';

import 'highlight_camera_controller.dart';
import 'messages.g.dart';

/// Acabamento e destino do highlight — não precisa da câmera aberta.
class HighlightEditor {
  HighlightEditor._();

  static final HighlightCameraHostApi _host = HighlightCameraHostApi();

  /// Recorta [trimStart, trimEnd], aplica câmera lenta em [slowStart, slowEnd]
  /// (se informado) e desenha [overlayPngPath] no canto inferior direito.
  /// Os tempos são do arquivo de entrada.
  static Future<ExportedClip> export({
    required String inputPath,
    required String outputPath,
    required Duration trimStart,
    required Duration trimEnd,
    Duration? slowStart,
    Duration? slowEnd,
    double slowFactor = 0.5,
    String? overlayPngPath,
  }) async {
    try {
      return await _host.export(
        ExportRequest(
          inputPath: inputPath,
          outputPath: outputPath,
          trimStartMs: trimStart.inMilliseconds,
          trimEndMs: trimEnd.inMilliseconds,
          slowStartMs: slowStart?.inMilliseconds,
          slowEndMs: slowEnd?.inMilliseconds,
          slowFactor: slowFactor,
          overlayPngPath: overlayPngPath,
        ),
      );
    } on PlatformException catch (e) {
      throw HighlightCameraException(e.code, e.message ?? 'Não foi possível gerar o vídeo.');
    }
  }

  /// Monta [segments] (de um ou mais arquivos) num vídeo só, um depois do
  /// outro, no quadro [width]x[height]: encaixados ([TimelineFit.fit]) ou
  /// recortados pelo centro ([TimelineFit.fill]). [watermarkPngPaths] são
  /// PNGs do tamanho do quadro, por cima de tudo nos trechos com `watermark`:
  /// com mais de um, revezam a cada [watermarkInterval] do vídeo final. O
  /// `overlayPngPath` de cada trecho, também do tamanho do quadro, só durante ele.
  ///
  /// [colorMatrix]: a matriz 4x5 do `ColorFilter.matrix` (filtro nos trechos
  /// de vídeo). [musicPath]: música de fundo a partir de [musicStart], com
  /// fade no fim; [musicVolume] e [originalVolume] de 0 a 1.
  static Future<ExportedClip> exportTimeline({
    required List<TimelineSegment> segments,
    required String outputPath,
    required int width,
    required int height,
    TimelineFit fit = TimelineFit.fit,
    List<String>? watermarkPngPaths,
    Duration watermarkInterval = const Duration(seconds: 3),
    List<double>? colorMatrix,
    String? musicPath,
    Duration musicStart = Duration.zero,
    double musicVolume = 1,
    double originalVolume = 1,
  }) async {
    try {
      return await _host.exportTimeline(
        TimelineRequest(
          segments: segments,
          outputPath: outputPath,
          // Encoders exigem lados pares.
          width: width ~/ 2 * 2,
          height: height ~/ 2 * 2,
          fit: fit,
          watermarkPngPaths: watermarkPngPaths,
          watermarkIntervalMs: watermarkInterval.inMilliseconds,
          colorMatrix: colorMatrix,
          musicPath: musicPath,
          musicStartMs: musicStart.inMilliseconds,
          musicVolume: musicVolume,
          originalVolume: originalVolume,
        ),
      );
    } on PlatformException catch (e) {
      throw HighlightCameraException(e.code, e.message ?? 'Não foi possível montar o vídeo.');
    }
  }

  /// Grava em [outputPath] (JPEG) o quadro **exato** de [time] em [inputPath],
  /// na orientação de exibição. [maxSide] limita o maior lado (0 = original).
  static Future<String> frameAt({
    required String inputPath,
    required Duration time,
    required String outputPath,
    int maxSide = 0,
  }) async {
    try {
      return await _host.frameAt(
        FrameRequest(inputPath: inputPath, timeMs: time.inMilliseconds, outputPath: outputPath, maxSide: maxSide),
      );
    } on PlatformException catch (e) {
      throw HighlightCameraException(e.code, e.message ?? 'Não foi possível ler o quadro do vídeo.');
    }
  }

  /// Salva na galeria (álbum [album] no Android; "Recentes" no iOS).
  static Future<void> saveToGallery(String path, {String album = 'Atleta do Vôlei'}) async {
    try {
      await _host.saveToGallery(path, album);
    } on PlatformException catch (e) {
      throw HighlightCameraException(e.code, e.message ?? 'Não foi possível salvar na galeria.');
    }
  }
}
