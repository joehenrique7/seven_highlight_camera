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

  /// Junta vários ângulos do mesmo lance num vídeo só, um depois do outro,
  /// cada um encaixado (sem cortar) no quadro [width]x[height].
  static Future<ExportedClip> exportReplay({
    required List<String> inputPaths,
    required String outputPath,
    required int width,
    required int height,
    String? overlayPngPath,
  }) async {
    try {
      return await _host.exportReplay(
        ReplayRequest(
          inputPaths: inputPaths,
          outputPath: outputPath,
          width: width,
          height: height,
          overlayPngPath: overlayPngPath,
        ),
      );
    } on PlatformException catch (e) {
      throw HighlightCameraException(e.code, e.message ?? 'Não foi possível gerar o replay.');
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
