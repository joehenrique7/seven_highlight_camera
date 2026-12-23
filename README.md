# seven_highlight_camera

Câmera de highlights para o app Atleta do Vôlei (Android e iOS).

A câmera grava sem parar e guarda na memória só os últimos segundos de vídeo, já comprimidos em H.264. A cada toque sai um MP4 desse trecho, sem recodificar e sem interromper a gravação.

- `HighlightCameraController`: abre a câmera, mantém o buffer (15 s por padrão) e faz o corte com `capture()`. O corte é pedido por instante absoluto (`end`), o que permite alinhar vários aparelhos no mesmo instante.
- `HighlightCameraPreview`: preview já girado para a orientação da gravação.
- `HighlightEditor.export()`: recorte, câmera lenta num trecho e marca d'água (PNG) no canto inferior direito.
- `HighlightEditor.exportTimeline()`: montagem — trechos de um ou mais arquivos em sequência, cada um com velocidade e selo próprios, encaixados ou recortados no quadro final, com marca d'água (PNGs do tamanho do quadro, que podem revezar no tempo). O desenho da montagem fica no Dart.
- `HighlightEditor.saveToGallery()`: salva na galeria.
- Gatilho físico: teclas de volume e controles Bluetooth de selfie (Android; iOS 17.2+).
- Apple Watch como controle (iOS): `setWatchLinkEnabled`, `updateWatchState` e `watchActionHandler`. O app do relógio fica no app hospedeiro; o contrato das mensagens está em `ios/.../WatchLink.swift`.

Nativo: Camera2 + MediaCodec + Media3 Transformer **1.8.0** no Android; AVFoundation + VideoToolbox no iOS (15+). A ponte com o Dart usa Pigeon (`pigeon/messages.dart`).

O app de exemplo (`example/`) é uma bancada de teste do buffer e precisa de aparelho físico.
