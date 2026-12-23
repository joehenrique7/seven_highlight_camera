import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

import 'messages.g.dart';

/// Estado da câmera de highlights.
///
/// Uma instância por tela. Abrir começa a encher o buffer; [capture] devolve o
/// arquivo dos últimos segundos sem parar a gravação.
class HighlightCameraController extends ChangeNotifier implements HighlightCameraEventsApi {
  HighlightCameraController({@visibleForTesting HighlightCameraHostApi? hostApi})
    : _host = hostApi ?? HighlightCameraHostApi() {
    HighlightCameraEventsApi.setUp(this);
  }

  final HighlightCameraHostApi _host;

  CameraSession? _session;
  CameraSession? get session => _session;
  bool get isOpen => _session != null;

  int _bufferSeconds = 15;
  int get bufferSeconds => _bufferSeconds;

  /// Último erro vindo do nativo (câmera tomada por outro app, encoder, etc.).
  HighlightCameraException? _error;
  HighlightCameraException? get error => _error;

  bool _disposed = false;

  /// Chamado quando um botão físico dispara o highlight (volume, controle Bluetooth de selfie).
  VoidCallback? onTrigger;
  bool _hardwareTrigger = false;

  /// Pedido do Apple Watch (lance, duração, pausa). Devolve se foi aceito: o
  /// relógio vibra de sucesso ou de recusa. Sem handler, tudo é recusado.
  bool Function(WatchAction action)? watchActionHandler;
  bool _watchLink = false;

  /// O app do relógio está aberto e conversando com este iPhone.
  bool _watchReachable = false;
  bool get watchReachable => _watchReachable;

  bool get _isIos => defaultTargetPlatform == TargetPlatform.iOS;

  Future<void> open({
    CameraLens lens = CameraLens.back,
    CaptureOrientation orientation = CaptureOrientation.landscape,
    int bufferSeconds = 15,
    int targetFps = 60,
    int targetWidth = 1920,
    int targetHeight = 1080,
    int videoBitrate = 12000000,
    bool enableAudio = true,
  }) async {
    _error = null;
    _bufferSeconds = bufferSeconds;
    try {
      _session = await _host.open(
        CameraConfig(
          lens: lens,
          orientation: orientation,
          bufferSeconds: bufferSeconds,
          targetFps: targetFps,
          targetWidth: targetWidth,
          targetHeight: targetHeight,
          videoBitrate: videoBitrate,
          enableAudio: enableAudio,
        ),
      );
    } on PlatformException catch (e) {
      _session = null;
      _error = HighlightCameraException(e.code, e.message ?? 'Não foi possível abrir a câmera.');
      rethrow;
    } finally {
      _notify();
    }
  }

  Future<void> close() async {
    if (_session == null) return;
    _session = null;
    _notify();
    await _host.close();
  }

  Future<void> setBufferSeconds(int seconds) async {
    _bufferSeconds = seconds;
    await _host.setBufferSeconds(seconds);
    _notify();
  }

  /// Quanto já há no buffer — enche até [bufferSeconds] depois de abrir.
  Future<Duration> buffered() async => Duration(milliseconds: await _host.bufferedMs());

  /// Gera o MP4 do trecho que termina em [end] (padrão: agora).
  ///
  /// [end] no futuro faz o nativo esperar os quadros — é como se pega o fim do
  /// lance, e como vários aparelhos cortam o mesmo instante. O início real sai em
  /// [CapturedClip.startEpochMs]: o corte começa num quadro-chave, até ~1s antes.
  Future<CapturedClip> capture({required String outputPath, Duration? duration, DateTime? end}) async {
    final length = duration ?? Duration(seconds: _bufferSeconds);
    final until = end ?? DateTime.now();
    // O nativo espera os quadros até [end] e depois grava o arquivo; se algo
    // travar lá, a tela não pode ficar girando para sempre.
    final wait = until.difference(DateTime.now());
    final limit = (wait.isNegative ? Duration.zero : wait) + const Duration(seconds: 20);
    try {
      return await _host
          .capture(
            CaptureRequest(
              durationMs: length.inMilliseconds,
              endEpochMs: until.millisecondsSinceEpoch,
              outputPath: outputPath,
            ),
          )
          .timeout(limit);
    } on TimeoutException {
      throw const HighlightCameraException('timeout', 'O highlight demorou demais para ser gerado. Tente de novo.');
    } on PlatformException catch (e) {
      throw HighlightCameraException(e.code, e.message ?? 'Não foi possível gerar o highlight.');
    }
  }

  /// Para que lado a tela está agora (retrato, deitada à esquerda ou à direita).
  Future<CaptureOrientation> currentOrientation() => _host.currentOrientation();

  /// Liga os botões físicos como gatilho. No Android as teclas de volume chegam
  /// ao Flutter e são consumidas aqui (o volume não muda); no iOS quem escuta é o
  /// AVCaptureEventInteraction (iOS 17.2+), do lado nativo.
  Future<void> setHardwareTriggerEnabled(bool enabled) async {
    if (_hardwareTrigger == enabled) return;
    _hardwareTrigger = enabled;
    if (defaultTargetPlatform == TargetPlatform.android) {
      if (enabled) {
        HardwareKeyboard.instance.addHandler(_handleKey);
      } else {
        HardwareKeyboard.instance.removeHandler(_handleKey);
      }
    } else {
      await _host.setHardwareTriggerEnabled(enabled);
    }
  }

  /// Liga o app do Apple Watch como controle (só iOS; no Android não faz nada).
  Future<void> setWatchLinkEnabled(bool enabled) async {
    if (_watchLink == enabled || !_isIos) return;
    _watchLink = enabled;
    if (!enabled && _watchReachable) {
      _watchReachable = false;
      _notify();
    }
    await _host.setWatchLinkEnabled(enabled);
  }

  /// Manda ao relógio o que ele mostra. Ignorado com a conversa desligada.
  Future<void> updateWatchState(WatchState state) async {
    if (!_watchLink) return;
    await _host.updateWatchState(state);
  }

  bool _handleKey(KeyEvent event) {
    final isVolume =
        event.logicalKey == LogicalKeyboardKey.audioVolumeUp || event.logicalKey == LogicalKeyboardKey.audioVolumeDown;
    if (!isVolume) return false;
    // Só o "apertou" dispara; repetição e soltura são engolidas para o volume não mudar.
    if (event is KeyDownEvent) onTrigger?.call();
    return true;
  }

  /// Vindo do nativo (iOS).
  @override
  void onHardwareTrigger() => onTrigger?.call();

  @override
  bool onWatchAction(WatchAction action) => watchActionHandler?.call(action) ?? false;

  @override
  void onWatchReachability(bool reachable) {
    if (_watchReachable == reachable) return;
    _watchReachable = reachable;
    _notify();
  }

  @override
  void onError(String code, String message) {
    _error = HighlightCameraException(code, message);
    _notify();
  }

  @override
  void dispose() {
    _disposed = true;
    if (_hardwareTrigger) {
      HardwareKeyboard.instance.removeHandler(_handleKey);
      if (defaultTargetPlatform != TargetPlatform.android) _host.setHardwareTriggerEnabled(false);
    }
    if (_watchLink) _host.setWatchLinkEnabled(false);
    HighlightCameraEventsApi.setUp(null);
    if (_session != null) {
      _session = null;
      _host.close();
    }
    super.dispose();
  }

  void _notify() {
    if (!_disposed) notifyListeners();
  }
}

class HighlightCameraException implements Exception {
  const HighlightCameraException(this.code, this.message);

  final String code;
  final String message;

  @override
  String toString() => 'HighlightCameraException($code): $message';
}
