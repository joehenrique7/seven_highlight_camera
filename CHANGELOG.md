## 0.5.0

* Apple Watch como controle (iOS, `WatchConnectivity`): `HighlightCameraController.setWatchLinkEnabled`, `updateWatchState(WatchState)` e o callback `watchActionHandler`, que recebe `WatchAction` (lance com o instante do toque no relógio, duração, pausa) e devolve se aceitou; `watchReachable` diz se o app do relógio está aberto. O plugin não traz o app do relógio: ele é um target watchOS do app hospedeiro, que fala o contrato descrito em `WatchLink.swift`.
* Android: os métodos novos não fazem nada (sem Wear OS por enquanto).

## 0.4.0

* `HighlightEditor.frameAt`: o quadro exato de um instante do vídeo, em JPEG e já na orientação de exibição (iOS: `AVAssetImageGenerator` com tolerância zero; Android: `MediaMetadataRetriever.OPTION_CLOSEST`). Base da transição de giro do app, que congela a imagem no ponto da troca.
* `exportTimeline`: a marca d'água passa a ser `watermarkPngPaths`, PNGs **do tamanho do quadro** (o app decide onde desenha), que revezam a cada `watermarkInterval` (padrão 3 s) no relógio do vídeo final — para o @ trocar de lugar durante o vídeo. Android: `RotatingWatermark` (`BitmapOverlay` por trecho, com o início do trecho no vídeo); iOS: o `TimelineCompositor` escolhe pelo `compositionTime`.
* **Quebra**: `watermarkPngPath` (PNG colado no canto inferior direito) foi removido. O antigo comportamento é um PNG só, do tamanho do quadro, com a marca desenhada no canto.
* Android: imagem parada (`still`) aceita a partir de 30 ms (um quadro), para animações feitas de imagens em sequência. Trecho de vídeo continua com mínimo de 100 ms.

## 0.3.0

* `exportTimeline` com filtro de cor (`colorMatrix`, a mesma matriz 4x5 do `ColorFilter.matrix` do Flutter, só nos trechos de vídeo), música de fundo (`musicPath`, `musicStartMs`, `musicVolume`, com fade no fim) e volume do som original (`originalVolume`).
* Transição por trecho em `TimelineSegment`: `fadeInMs`/`fadeOutMs` (para o preto, ou para o branco com `fadeWhite`) e `zoomInMs` (entra ampliado em 1,2x e volta ao normal). Os tempos são do vídeo final; os trechos continuam sem se sobrepor.
* iOS: a montagem passa a ser desenhada por um compositor próprio (`TimelineCompositor`, Core Image) em vez de camadas do Core Animation, que não combinam com filtro de cor.

## 0.2.0

* `exportTimeline` substitui `exportReplay`: a montagem passa a ser uma lista de trechos (arquivo, início, fim, velocidade e selo de quadro inteiro), encaixados (`TimelineFit.fit`) ou recortados pelo centro (`TimelineFit.fill`). Quem decide a montagem (replay de TV, corte de câmeras, formato Story/Feed) é o app.
* Trecho de imagem parada (`still`), para cartões como o de encerramento, e marca d'água ligada por trecho (`watermark`).
* **Quebra**: `HighlightEditor.exportReplay` foi removido. O antigo comportamento é um `exportTimeline` com cada ângulo inteiro, em 1x, `fit`.

## 0.1.2

* Android: o relógio dos quadros é conferido no primeiro quadro, em vez de confiar no `SENSOR_INFO_TIMESTAMP_SOURCE` declarado pela câmera. Em aparelho que declara um relógio e carimba em outro (Galaxy A12), o corte saía com menos de 1 s.

## 0.1.1

* Corte com limite de tempo: a tela não fica mais girando para sempre se o nativo travar.
* Orientação deitada para a direita (`CaptureOrientation.landscapeRight`) e `currentOrientation()` para saber o lado da tela.
* `exportReplay`: junta os ângulos do multicâmera num vídeo só, com marca d'água.

## 0.1.0

* Versão inicial: buffer circular de vídeo, corte sem recodificar, preview, exportação com recorte, câmera lenta e marca d'água, salvamento na galeria e gatilho por botões físicos.
