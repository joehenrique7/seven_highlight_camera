import 'package:pigeon/pigeon.dart';

// Contrato entre o Dart e o código nativo (CameraX/Camera2 + MediaCodec no
// Android, AVFoundation + VideoToolbox no iOS). Depois de editar:
//   dart run pigeon --input pigeon/messages.dart

@ConfigurePigeon(
  PigeonOptions(
    dartPackageName: 'seven_highlight_camera',
    dartOut: 'lib/src/messages.g.dart',
    kotlinOut:
        'android/src/main/kotlin/br/com/atletadovolei/seven_highlight_camera/Messages.g.kt',
    kotlinOptions: KotlinOptions(package: 'br.com.atletadovolei.seven_highlight_camera'),
    swiftOut: 'ios/seven_highlight_camera/Sources/seven_highlight_camera/Messages.g.swift',
  ),
)
enum CameraLens { back, front }

/// Como o aparelho está, olhando a tela. [landscape] é girado no sentido
/// anti-horário (DeviceOrientation.landscapeLeft do Flutter); [landscapeRight],
/// no horário. Valor novo entra no fim: o índice vai pela ponte.
enum CaptureOrientation { portrait, landscape, landscapeRight }

/// O que se pede ao abrir a câmera. O nativo escolhe o formato suportado mais
/// próximo e devolve o que de fato ficou em [CameraSession].
class CameraConfig {
  CameraConfig({
    required this.lens,
    required this.orientation,
    required this.bufferSeconds,
    required this.targetFps,
    required this.targetWidth,
    required this.targetHeight,
    required this.videoBitrate,
    required this.enableAudio,
  });

  CameraLens lens;
  CaptureOrientation orientation;

  /// Quanto vídeo fica guardado na memória. O corte não pode pedir mais que isso.
  int bufferSeconds;
  int targetFps;

  /// Sempre no sentido paisagem (largura >= altura); a orientação é aplicada à parte.
  int targetWidth;
  int targetHeight;
  int videoBitrate;
  bool enableAudio;
}

class CameraSession {
  CameraSession({
    required this.textureId,
    required this.previewWidth,
    required this.previewHeight,
    required this.previewQuarterTurns,
    required this.fps,
  });

  int textureId;

  /// Tamanho do quadro como sai do sensor (antes da rotação).
  int previewWidth;
  int previewHeight;

  /// Quartos de volta (horário) que o Dart aplica ao preview para ele ficar em pé.
  int previewQuarterTurns;

  /// Quadros por segundo efetivos. 60 permite câmera lenta 2x depois.
  int fps;
}

class CaptureRequest {
  CaptureRequest({required this.durationMs, required this.endEpochMs, required this.outputPath});

  /// Duração do corte, terminando em [endEpochMs].
  int durationMs;

  /// Instante final do corte no relógio de parede (ms desde a época). Se estiver
  /// no futuro, o nativo espera os quadros chegarem — é o que permite pegar o
  /// fim do lance, e alinhar vários celulares no mesmo instante.
  int endEpochMs;
  String outputPath;
}

class CapturedClip {
  CapturedClip({
    required this.path,
    required this.durationMs,
    required this.width,
    required this.height,
    required this.fps,
    required this.startEpochMs,
  });

  String path;
  int durationMs;

  /// Já na orientação final (o vídeo sai com a rotação aplicada/indicada).
  int width;
  int height;
  int fps;

  /// Instante real do primeiro quadro (o corte começa num quadro-chave, então
  /// pode ser até ~1s antes do pedido).
  int startEpochMs;
}

/// Acabamento do highlight: recorte, câmera lenta opcional e marca d'água.
/// Ao contrário do corte do buffer, aqui o vídeo é recodificado.
class ExportRequest {
  ExportRequest({
    required this.inputPath,
    required this.outputPath,
    required this.trimStartMs,
    required this.trimEndMs,
    this.slowStartMs,
    this.slowEndMs,
    required this.slowFactor,
    this.overlayPngPath,
  });

  String inputPath;
  String outputPath;
  int trimStartMs;
  int trimEndMs;

  /// Trecho em câmera lenta, no tempo do arquivo de entrada (dentro do recorte).
  int? slowStartMs;
  int? slowEndMs;

  /// 0.5 = metade da velocidade.
  double slowFactor;

  /// PNG desenhado no canto inferior direito, no tamanho em pixels em que deve
  /// aparecer no vídeo (o Dart dimensiona pela largura do clipe).
  String? overlayPngPath;
}

/// Replay multiângulo: os clipes em sequência, cada um encaixado (sem cortar,
/// com faixa preta se preciso) no quadro [width]x[height], com a marca d'água
/// por cima do vídeo inteiro.
class ReplayRequest {
  ReplayRequest({
    required this.inputPaths,
    required this.outputPath,
    required this.width,
    required this.height,
    this.overlayPngPath,
  });

  List<String> inputPaths;
  String outputPath;
  int width;
  int height;
  String? overlayPngPath;
}

class ExportedClip {
  ExportedClip({required this.path, required this.durationMs});

  String path;
  int durationMs;
}

@HostApi()
abstract class HighlightCameraHostApi {
  @async
  CameraSession open(CameraConfig config);

  @async
  void close();

  /// Muda o tamanho do buffer sem reabrir a câmera.
  void setBufferSeconds(int seconds);

  /// Quanto vídeo já existe no buffer (cresce até bufferSeconds após abrir).
  int bufferedMs();

  @async
  CapturedClip capture(CaptureRequest request);

  @async
  ExportedClip export(ExportRequest request);

  /// Junta vários ângulos do mesmo lance num vídeo só, um depois do outro.
  @async
  ExportedClip exportReplay(ReplayRequest request);

  /// Salva o vídeo na galeria, no álbum [album] quando a plataforma permite.
  @async
  void saveToGallery(String path, String album);

  /// Botões físicos como gatilho (volume, controle Bluetooth de selfie).
  /// No iOS usa AVCaptureEventInteraction (17.2+); no Android o Dart escuta as
  /// teclas de volume direto, então aqui não faz nada.
  void setHardwareTriggerEnabled(bool enabled);

  /// Para que lado a tela está agora. O Flutter só diz se ela está deitada,
  /// não para qual lado — e o lado decide se o vídeo sai de cabeça para baixo.
  CaptureOrientation currentOrientation();
}

@FlutterApi()
abstract class HighlightCameraEventsApi {
  /// Câmera interrompida (ligação, outro app tomou a câmera, erro do encoder).
  void onError(String code, String message);

  /// Botão físico apertado (só iOS; ver setHardwareTriggerEnabled).
  void onHardwareTrigger();
}
