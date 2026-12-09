import 'package:flutter/widgets.dart';

import 'highlight_camera_controller.dart';

/// Preview da câmera, já girado para a orientação da gravação.
class HighlightCameraPreview extends StatelessWidget {
  const HighlightCameraPreview({super.key, required this.controller, this.placeholder});

  final HighlightCameraController controller;
  final Widget? placeholder;

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: controller,
      builder: (context, _) {
        final session = controller.session;
        if (session == null) return placeholder ?? const SizedBox.shrink();

        final turns = session.previewQuarterTurns;
        final width = session.previewWidth.toDouble();
        final height = session.previewHeight.toDouble();
        final ratio = turns.isOdd ? height / width : width / height;

        return AspectRatio(
          aspectRatio: ratio,
          child: RotatedBox(
            quarterTurns: turns,
            child: Texture(textureId: session.textureId),
          ),
        );
      },
    );
  }
}
