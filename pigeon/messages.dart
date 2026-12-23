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

/// Como um trecho ocupa o quadro final quando a proporção não bate.
/// [fit] encaixa inteiro (faixa preta onde sobrar); [fill] preenche e corta as
/// bordas pelo centro (deitado → Story 9:16, por exemplo).
enum TimelineFit { fit, fill }

/// Um pedaço da linha do tempo: um trecho de um arquivo, numa velocidade.
class TimelineSegment {
  TimelineSegment({
    required this.inputPath,
    required this.startMs,
    required this.endMs,
    required this.speed,
    required this.still,
    required this.watermark,
    this.overlayPngPath,
    this.fadeInMs,
    this.fadeOutMs,
    this.fadeWhite,
    this.zoomInMs,
  });

  /// Vídeo; ou, com [still], uma imagem (PNG) do tamanho do quadro final.
  String inputPath;

  /// [inputPath] é uma imagem parada, mostrada por `endMs - startMs` (o cartão
  /// de encerramento, por exemplo). Precisa vir depois de um trecho de vídeo.
  bool still;

  /// Desenha a marca d'água da [TimelineRequest] neste trecho. Desligado no
  /// cartão de encerramento, que já é a marca.
  bool watermark;

  /// Trecho no tempo do arquivo de entrada.
  int startMs;
  int endMs;

  /// 1.0 = normal; 0.5 = câmera lenta. Limitado a [0.1, 1.0].
  double speed;

  /// PNG do tamanho do quadro final, por cima só deste trecho (selo "REPLAY",
  /// nome da câmera...). Transparente onde não desenha.
  String? overlayPngPath;

  // Transição: medida no tempo do vídeo final (já com a velocidade), e
  // desenhada só neste trecho — os trechos não se sobrepõem, então a troca é
  // "sai escurecendo → entra clareando" entre dois trechos vizinhos.

  /// O trecho entra saindo do preto (ou do branco, com [fadeWhite]) nesse tempo.
  int? fadeInMs;

  /// O trecho sai indo para o preto (ou para o branco) nesse tempo, no fim.
  int? fadeOutMs;

  /// O fade vai para o branco (clarão) em vez do preto.
  bool? fadeWhite;

  /// O trecho entra com zoom (ampliado, voltando ao normal) nesse tempo.
  /// Não muda selos nem marca d'água, só o quadro.
  int? zoomInMs;
}

/// Montagem genérica: os trechos um depois do outro, cada um encaixado ou
/// recortado no quadro [width]x[height], com a marca d'água por cima de tudo.
/// O desenho da montagem (que trecho, de qual ângulo, em que velocidade) é
/// decidido no Dart; o nativo só executa.
class TimelineRequest {
  TimelineRequest({
    required this.segments,
    required this.outputPath,
    required this.width,
    required this.height,
    required this.fit,
    this.watermarkPngPaths,
    required this.watermarkIntervalMs,
    this.colorMatrix,
    this.musicPath,
    required this.musicStartMs,
    required this.musicVolume,
    required this.originalVolume,
  });

  List<TimelineSegment> segments;
  String outputPath;
  int width;
  int height;
  TimelineFit fit;

  /// Marca d'água: PNGs do tamanho do quadro final, por cima de tudo nos
  /// trechos com `watermark`. Com mais de um, revezam a cada
  /// [watermarkIntervalMs] do vídeo final (o @ que troca de lugar, como no
  /// TikTok), contando do começo do vídeo e não de cada trecho.
  List<String>? watermarkPngPaths;
  int watermarkIntervalMs;

  /// Filtro de cor dos trechos de vídeo (não das imagens paradas, selos nem
  /// marca): a mesma matriz 4x5 do `ColorFilter.matrix` do Flutter, linha a
  /// linha (R, G, B, A), com o deslocamento na 5ª coluna em 0..255. Assim a
  /// prévia no app e o vídeo final usam exatamente a mesma conta.
  List<double>? colorMatrix;

  /// Música de fundo (m4a/mp3/aac), tocada a partir de [musicStartMs] por todo
  /// o vídeo, saindo em fade no fim.
  String? musicPath;
  int musicStartMs;

  /// 0..1. Com música, o som da quadra costuma ficar baixo ou mudo.
  double musicVolume;
  double originalVolume;
}

class ExportedClip {
  ExportedClip({required this.path, required this.durationMs});

  String path;
  int durationMs;
}

/// Um quadro exato do vídeo, para congelar a imagem (a transição de giro do
/// app). Sem tolerância: é o quadro de [timeMs], não o quadro-chave mais perto.
class FrameRequest {
  FrameRequest({required this.inputPath, required this.timeMs, required this.outputPath, required this.maxSide});

  String inputPath;
  int timeMs;

  /// JPEG, já na orientação de exibição (rotação do arquivo aplicada).
  String outputPath;

  /// Maior lado da imagem, em pixels; 0 = tamanho original.
  int maxSide;
}

/// O que o Apple Watch pediu. Valor novo entra no fim: o índice vai pela ponte.
enum WatchActionKind { capture, setBufferSeconds, togglePause }

/// Pedido vindo do relógio. [epochMs] é o instante do toque no relógio do
/// Watch (capture); [seconds], a duração escolhida (setBufferSeconds).
class WatchAction {
  WatchAction({required this.kind, this.epochMs, this.seconds});

  WatchActionKind kind;
  int? epochMs;
  int? seconds;
}

/// O que o relógio mostra. Vai inteiro a cada mudança; o cronômetro da partida
/// segue sozinho no relógio a partir de [matchTimeMs].
class WatchState {
  WatchState({
    required this.recording,
    required this.ready,
    required this.paused,
    required this.bufferSeconds,
    required this.bufferedSeconds,
    required this.bufferOptions,
    required this.captured,
    required this.generating,
    required this.matchTimeMs,
    required this.multicam,
    required this.language,
  });

  /// Câmera aberta na tela de gravação.
  bool recording;

  /// Um toque agora vira lance (buffer cheio, partida rodando).
  bool ready;
  bool paused;
  int bufferSeconds;
  int bufferedSeconds;
  List<int> bufferOptions;
  int captured;
  int generating;
  int matchTimeMs;

  /// Multicâmera ativa: o toque do relógio também vai para os outros aparelhos.
  bool multicam;

  /// Idioma do app (pt_BR, en, es): o relógio segue o app, não o sistema.
  String language;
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

  /// Monta vários trechos (de um ou mais arquivos) num vídeo só.
  @async
  ExportedClip exportTimeline(TimelineRequest request);

  /// Salva o vídeo na galeria, no álbum [album] quando a plataforma permite.
  /// Grava o quadro pedido e devolve o caminho do arquivo.
  @async
  String frameAt(FrameRequest request);

  @async
  void saveToGallery(String path, String album);

  /// Botões físicos como gatilho (volume, controle Bluetooth de selfie).
  /// No iOS usa AVCaptureEventInteraction (17.2+); no Android o Dart escuta as
  /// teclas de volume direto, então aqui não faz nada.
  void setHardwareTriggerEnabled(bool enabled);

  /// Para que lado a tela está agora. O Flutter só diz se ela está deitada,
  /// não para qual lado — e o lado decide se o vídeo sai de cabeça para baixo.
  CaptureOrientation currentOrientation();

  /// Liga a conversa com o app do Apple Watch (só iOS; no Android não faz nada).
  /// Desligada, o relógio mostra "abra a gravação no iPhone".
  void setWatchLinkEnabled(bool enabled);

  /// Manda o estado da gravação para o relógio.
  void updateWatchState(WatchState state);
}

@FlutterApi()
abstract class HighlightCameraEventsApi {
  /// Câmera interrompida (ligação, outro app tomou a câmera, erro do encoder).
  void onError(String code, String message);

  /// Botão físico apertado (só iOS; ver setHardwareTriggerEnabled).
  void onHardwareTrigger();

  /// Pedido do Apple Watch. Devolve se foi aceito (o relógio vibra de acordo).
  bool onWatchAction(WatchAction action);

  /// O app do relógio abriu ou fechou (dá para mandar e receber na hora).
  void onWatchReachability(bool reachable);
}
