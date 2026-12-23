/// Câmera de highlights: grava sem parar, guarda só os últimos segundos na
/// memória e gera um MP4 sob demanda — sem recodificar o vídeo.
library;

export 'src/highlight_camera_controller.dart';
export 'src/highlight_camera_preview.dart';
export 'src/highlight_editor.dart';
export 'src/messages.g.dart' show
        CameraLens,
        CaptureOrientation,
        CameraSession,
        CapturedClip,
        ExportedClip,
        TimelineFit,
        TimelineSegment,
        WatchAction,
        WatchActionKind,
        WatchState;
