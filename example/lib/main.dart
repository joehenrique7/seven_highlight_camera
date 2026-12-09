import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:path_provider/path_provider.dart';
import 'package:permission_handler/permission_handler.dart';
import 'package:seven_highlight_camera/seven_highlight_camera.dart';
import 'package:video_player/video_player.dart';

/// Bancada de teste do buffer: abre a câmera em paisagem, marca highlights e
/// reproduz o último corte. Rodar num aparelho físico.
void main() => runApp(const MaterialApp(home: HighlightBench()));

class HighlightBench extends StatefulWidget {
  const HighlightBench({super.key});

  @override
  State<HighlightBench> createState() => _HighlightBenchState();
}

class _HighlightBenchState extends State<HighlightBench> {
  final _camera = HighlightCameraController();
  final _log = <String>[];
  VideoPlayerController? _player;
  bool _busy = false;

  @override
  void initState() {
    super.initState();
    SystemChrome.setPreferredOrientations([DeviceOrientation.landscapeLeft]);
    _start();
  }

  Future<void> _start() async {
    final statuses = await [Permission.camera, Permission.microphone].request();
    if (statuses[Permission.camera] != PermissionStatus.granted) {
      _add('Sem permissão de câmera');
      return;
    }
    try {
      await _camera.open();
      final s = _camera.session!;
      _add('Aberta: ${s.previewWidth}x${s.previewHeight} @ ${s.fps}fps, giro ${s.previewQuarterTurns}');
    } on Exception catch (e) {
      _add('Falha ao abrir: $e');
    }
  }

  Future<void> _highlight() async {
    if (_busy) return;
    setState(() => _busy = true);
    final watch = Stopwatch()..start();
    try {
      final dir = await getTemporaryDirectory();
      final path = '${dir.path}/highlight_${DateTime.now().millisecondsSinceEpoch}.mp4';
      final clip = await _camera.capture(outputPath: path);
      final size = await File(clip.path).length();
      _add(
        'Corte ${clip.durationMs}ms ${clip.width}x${clip.height} '
        '${(size / 1024 / 1024).toStringAsFixed(1)}MB em ${watch.elapsedMilliseconds}ms',
      );
      await _player?.dispose();
      final player = VideoPlayerController.file(File(clip.path));
      await player.initialize();
      await player.setLooping(true);
      await player.play();
      setState(() => _player = player);
    } on HighlightCameraException catch (e) {
      _add('Erro: ${e.message}');
    } finally {
      setState(() => _busy = false);
    }
  }

  void _add(String line) => setState(() => _log.insert(0, line));

  @override
  void dispose() {
    _camera.dispose();
    _player?.dispose();
    SystemChrome.setPreferredOrientations(DeviceOrientation.values);
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final player = _player;
    return Scaffold(
      backgroundColor: Colors.black,
      body: Row(
        children: [
          Expanded(flex: 3, child: Center(child: HighlightCameraPreview(controller: _camera))),
          Expanded(
            flex: 2,
            child: Column(
              children: [
                if (player != null)
                  AspectRatio(aspectRatio: player.value.aspectRatio, child: VideoPlayer(player)),
                Padding(
                  padding: const EdgeInsets.all(8),
                  child: FilledButton(
                    onPressed: _busy ? null : _highlight,
                    child: Text(_busy ? 'Gerando…' : 'HIGHLIGHT (${_camera.bufferSeconds}s)'),
                  ),
                ),
                Expanded(
                  child: ListView(
                    children: [
                      for (final line in _log)
                        Text(line, style: const TextStyle(color: Colors.white70, fontSize: 11)),
                    ],
                  ),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}
