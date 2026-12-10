## 0.1.2

* Android: o relógio dos quadros é conferido no primeiro quadro, em vez de confiar no `SENSOR_INFO_TIMESTAMP_SOURCE` declarado pela câmera. Em aparelho que declara um relógio e carimba em outro (Galaxy A12), o corte saía com menos de 1 s.

## 0.1.1

* Corte com limite de tempo: a tela não fica mais girando para sempre se o nativo travar.
* Orientação deitada para a direita (`CaptureOrientation.landscapeRight`) e `currentOrientation()` para saber o lado da tela.
* `exportReplay`: junta os ângulos do multicâmera num vídeo só, com marca d'água.

## 0.1.0

* Versão inicial: buffer circular de vídeo, corte sem recodificar, preview, exportação com recorte, câmera lenta e marca d'água, salvamento na galeria e gatilho por botões físicos.
