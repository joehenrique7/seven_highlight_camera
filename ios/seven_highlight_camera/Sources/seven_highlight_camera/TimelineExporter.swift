import AVFoundation
import CoreImage
import UIKit

/// Montagem (`exportTimeline`): trechos de um ou mais arquivos em sequência,
/// cada um com a sua velocidade, encaixados (`fit`) ou recortados pelo centro
/// (`fill`) no quadro final, com filtro de cor, selos, marca d'água, imagem
/// parada (cartão final) e música de fundo.
///
/// O quadro é desenhado por um compositor próprio ([TimelineCompositor]) e não
/// por camadas do Core Animation: filtro de cor não combina com a ferramenta de
/// animação do AVFoundation, e com o compositor cada trecho carrega tudo o que
/// precisa (enquadramento, filtro, selos) — sem tempo de camada para acertar.
enum TimelineExporter {
  /// A música sai em fade nesse trecho final.
  private static let musicFade = CMTime(value: 1500, timescale: 1000)

  static func export(_ request: TimelineRequest) async throws -> ExportedClip {
    guard !request.segments.isEmpty else {
      throw PigeonError(code: "export_failed", message: "Nada para montar.", details: nil)
    }
    let renderSize = CGSize(width: CGFloat(request.width), height: CGFloat(request.height))
    let composition = AVMutableComposition()
    guard
      let video = composition.addMutableTrack(withMediaType: .video, preferredTrackID: kCMPersistentTrackID_Invalid)
    else { throw PigeonError(code: "export_failed", message: "Falha ao montar o vídeo.", details: nil) }
    let audio = composition.addMutableTrack(withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid)

    // PNGs do tamanho do quadro: o compositor escolhe um pelo instante do vídeo.
    let watermarks = (request.watermarkPngPaths ?? []).compactMap(loadImage)
    let watermarkInterval = Double(request.watermarkIntervalMs) / 1000
    let filter = request.colorMatrix.flatMap(ColorMatrix.init)
    /// Os trechos, na ordem; viram instruções do compositor no fim (o último é
    /// esticado até a duração real da composição).
    var parts:
      [(
        start: CMTime, length: CMTime, content: TimelineInstruction.Content, overlays: [CIImage],
        watermark: Bool, transition: TimelineInstruction.Transition
      )] = []
    /// Os arquivos abertos ficam vivos até o fim: o cartão final usa a trilha do
    /// trecho anterior, e uma trilha de asset já liberado não serve.
    var assets: [AVURLAsset] = []
    var cursor = CMTime.zero
    var fps: Float = 30
    /// O fim do último trecho de vídeo: a imagem parada congela o quadro dele por baixo.
    var lastVideo: (track: AVAssetTrack, end: CMTime)?

    for segment in request.segments {
      var length: CMTime
      var content: TimelineInstruction.Content
      if segment.still {
        // A composição precisa de mídia de verdade no intervalo (um vazio no fim
        // seria cortado na exportação): o último quadro do trecho anterior,
        // esticado. O compositor desenha a imagem no lugar dele.
        guard let last = lastVideo, let image = loadImage(segment.inputPath) else {
          throw PigeonError(code: "invalid_range", message: "A imagem parada precisa vir depois de um vídeo.", details: nil)
        }
        let frame = CMTime(value: 1, timescale: CMTimeScale(max(fps.rounded(), 1)))
        try video.insertTimeRange(CMTimeRange(start: CMTimeSubtract(last.end, frame), duration: frame), of: last.track, at: cursor)
        length = CMTime(value: segment.endMs - segment.startMs, timescale: 1000)
        composition.scaleTimeRange(CMTimeRange(start: cursor, duration: frame), toDuration: length)
        content = .still(image)
      } else {
        let asset = AVURLAsset(url: URL(fileURLWithPath: segment.inputPath))
        assets.append(asset)
        guard let sourceVideo = try await asset.loadTracks(withMediaType: .video).first else { continue }
        let assetDuration = try await asset.load(.duration)
        let start = CMTime(value: max(segment.startMs, 0), timescale: 1000)
        let end = CMTimeMinimum(CMTime(value: segment.endMs, timescale: 1000), assetDuration)
        guard CMTimeSubtract(end, start).seconds >= 0.1 else {
          throw PigeonError(code: "invalid_range", message: "Trecho inválido na montagem.", details: nil)
        }
        let range = CMTimeRange(start: start, end: end)
        try video.insertTimeRange(range, of: sourceVideo, at: cursor)
        if let sourceAudio = try await asset.loadTracks(withMediaType: .audio).first {
          try? audio?.insertTimeRange(range, of: sourceAudio, at: cursor)
        }
        fps = max(fps, try await sourceVideo.load(.nominalFrameRate))

        // Câmera lenta: estica o trecho recém-inserido (vídeo e áudio juntos).
        length = range.duration
        let speed = min(max(segment.speed, 0.1), 1)
        if speed < 1 {
          let stretched = CMTimeMultiplyByFloat64(length, multiplier: 1 / speed)
          composition.scaleTimeRange(CMTimeRange(start: cursor, duration: length), toDuration: stretched)
          length = stretched
        }

        // Rotação do arquivo + escala (caber ou preencher) + centralizado, em
        // coordenadas com origem no canto superior esquerdo (as do AVFoundation).
        let transform = try await sourceVideo.load(.preferredTransform)
        let natural = try await sourceVideo.load(.naturalSize)
        let oriented = CGRect(origin: .zero, size: natural).applying(transform)
        let size = CGSize(width: abs(oriented.width), height: abs(oriented.height))
        let scaleX = renderSize.width / size.width
        let scaleY = renderSize.height / size.height
        let scale = request.fit == .fill ? max(scaleX, scaleY) : min(scaleX, scaleY)
        let fitted = transform
          .concatenating(CGAffineTransform(translationX: -oriented.minX, y: -oriented.minY))
          .concatenating(CGAffineTransform(scaleX: scale, y: scale))
          .concatenating(
            CGAffineTransform(
              translationX: (renderSize.width - size.width * scale) / 2,
              y: (renderSize.height - size.height * scale) / 2))
        content = .video(transform: fitted, sourceHeight: natural.height, filter: filter)
        lastVideo = (sourceVideo, end)
      }

      var overlays: [CIImage] = []
      if let path = segment.overlayPngPath, let image = loadImage(path) {
        overlays.append(image)
      }
      let transition = TimelineInstruction.Transition(
        fadeIn: Double(segment.fadeInMs ?? 0) / 1000, fadeOut: Double(segment.fadeOutMs ?? 0) / 1000,
        white: segment.fadeWhite ?? false, zoomIn: Double(segment.zoomInMs ?? 0) / 1000)
      parts.append((cursor, length, content, overlays, segment.watermark, transition))
      cursor = CMTimeAdd(cursor, length)
    }
    guard cursor > .zero else {
      throw PigeonError(code: "export_failed", message: "Nenhum trecho pôde ser lido.", details: nil)
    }

    let audioMix = try await mix(request, composition: composition, original: audio, duration: cursor)

    // As instruções precisam cobrir a composição inteira, sem buraco nem sobra
    // (senão a exportação para com "Operation Stopped"). Com trechos esticados,
    // o arredondamento das escalas de tempo pode deixar a composição um pouco
    // diferente da soma: o último trecho vai até a duração real.
    let total = composition.duration
    var instructions: [TimelineInstruction] = []
    for (i, part) in parts.enumerated() {
      let range =
        i == parts.count - 1
        ? CMTimeRange(start: part.start, end: max(total, CMTimeAdd(part.start, CMTime(value: 1, timescale: 600))))
        : CMTimeRange(start: part.start, duration: part.length)
      instructions.append(
        TimelineInstruction(
          timeRange: range, trackID: video.trackID, content: part.content, overlays: part.overlays,
          watermarks: part.watermark ? watermarks : [], watermarkInterval: watermarkInterval,
          transition: part.transition, renderSize: renderSize))
    }

    let videoComposition = AVMutableVideoComposition()
    videoComposition.customVideoCompositorClass = TimelineCompositor.self
    videoComposition.renderSize = renderSize
    videoComposition.frameDuration = CMTime(value: 1, timescale: CMTimeScale(fps.rounded()))
    videoComposition.instructions = instructions
    try await ClipExporter.write(
      composition: composition, videoComposition: videoComposition, to: request.outputPath, audioMix: audioMix)
    withExtendedLifetime(assets) {}
    return ExportedClip(path: request.outputPath, durationMs: Int64(total.seconds * 1000))
  }

  /// Volume do som original e, se houver, a música por baixo do vídeo inteiro,
  /// com fade no fim.
  private static func mix(
    _ request: TimelineRequest, composition: AVMutableComposition, original: AVMutableCompositionTrack?,
    duration: CMTime
  ) async throws -> AVAudioMix? {
    var parameters: [AVAudioMixInputParameters] = []
    let originalVolume = Float(min(max(request.originalVolume, 0), 1))
    if let original, originalVolume < 1 {
      let p = AVMutableAudioMixInputParameters(track: original)
      p.setVolume(originalVolume, at: .zero)
      parameters.append(p)
    }

    let musicVolume = Float(min(max(request.musicVolume, 0), 1))
    if let path = request.musicPath, musicVolume > 0 {
      let asset = AVURLAsset(url: URL(fileURLWithPath: path))
      if let source = try await asset.loadTracks(withMediaType: .audio).first,
        let track = composition.addMutableTrack(withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid)
      {
        let assetDuration = try await asset.load(.duration)
        let start = CMTimeMinimum(CMTime(value: request.musicStartMs, timescale: 1000), assetDuration)
        let end = CMTimeMinimum(CMTimeAdd(start, duration), assetDuration)
        if end > start {
          let range = CMTimeRange(start: start, end: end)
          try track.insertTimeRange(range, of: source, at: .zero)
          let p = AVMutableAudioMixInputParameters(track: track)
          let fade = CMTimeMinimum(musicFade, CMTimeMultiplyByRatio(range.duration, multiplier: 1, divisor: 2))
          p.setVolume(musicVolume, at: .zero)
          p.setVolumeRamp(
            fromStartVolume: musicVolume, toEndVolume: 0,
            timeRange: CMTimeRange(start: CMTimeSubtract(range.duration, fade), duration: fade))
          parameters.append(p)
        }
      }
    }
    guard !parameters.isEmpty else { return nil }
    let mix = AVMutableAudioMix()
    mix.inputParameters = parameters
    return mix
  }

  private static func loadImage(_ path: String) -> CIImage? {
    guard let image = UIImage(contentsOfFile: path)?.cgImage else { return nil }
    return CIImage(cgImage: ClipExporter.premultiplied(image) ?? image)
  }
}

/// A matriz 4x5 do `ColorFilter.matrix` do Flutter (linha a linha, deslocamento
/// em 0..255) como parâmetros do `CIColorMatrix`. A coluna do alfa é ignorada,
/// como no Android.
struct ColorMatrix {
  let r: CIVector
  let g: CIVector
  let b: CIVector
  let bias: CIVector

  init?(_ m: [Double]) {
    guard m.count == 20 else { return nil }
    r = CIVector(x: m[0], y: m[1], z: m[2], w: 0)
    g = CIVector(x: m[5], y: m[6], z: m[7], w: 0)
    b = CIVector(x: m[10], y: m[11], z: m[12], w: 0)
    bias = CIVector(x: m[4] / 255, y: m[9] / 255, z: m[14] / 255, w: 0)
  }

  func apply(_ image: CIImage) -> CIImage {
    image.applyingFilter(
      "CIColorMatrix",
      parameters: [
        "inputRVector": r, "inputGVector": g, "inputBVector": b,
        "inputAVector": CIVector(x: 0, y: 0, z: 0, w: 1), "inputBiasVector": bias,
      ])
  }
}

/// Um trecho da montagem, com tudo o que o compositor precisa para desenhá-lo.
final class TimelineInstruction: NSObject, AVVideoCompositionInstructionProtocol {
  enum Content {
    /// Quadro do vídeo: enquadramento (origem em cima à esquerda) e filtro.
    case video(transform: CGAffineTransform, sourceHeight: CGFloat, filter: ColorMatrix?)
    /// Imagem parada no lugar do vídeo.
    case still(CIImage)
  }

  /// A troca para o trecho vizinho, em segundos do vídeo final. Zero: corte seco.
  struct Transition {
    var fadeIn: Double = 0
    var fadeOut: Double = 0
    /// Fade para o branco (clarão) em vez do preto.
    var white = false
    var zoomIn: Double = 0

    /// O quanto o zoom de entrada amplia no primeiro quadro.
    static let zoomFrom: CGFloat = 1.2

    /// 1 = quadro normal; 0 = todo preto (ou branco), no instante [t] de um trecho de [length].
    func visibility(at t: Double, length: Double) -> Double {
      var k = 1.0
      if fadeIn > 0 { k = min(k, t / fadeIn) }
      if fadeOut > 0 { k = min(k, (length - t) / fadeOut) }
      return min(max(k, 0), 1)
    }

    /// Escala do quadro no instante [t]: começa em [zoomFrom] e desacelera até 1.
    func zoom(at t: Double) -> CGFloat {
      guard zoomIn > 0, t < zoomIn else { return 1 }
      let p = max(t / zoomIn, 0)
      let eased = 1 - pow(1 - p, 3)
      return 1 + (Self.zoomFrom - 1) * CGFloat(1 - eased)
    }
  }

  let timeRange: CMTimeRange
  let enablePostProcessing = false
  let containsTweening = true
  let requiredSourceTrackIDs: [NSValue]?
  let passthroughTrackID = kCMPersistentTrackID_Invalid

  let trackID: CMPersistentTrackID
  let content: Content
  /// Por cima do quadro (selo). Já posicionados.
  let overlays: [CIImage]
  /// Marca d'água, do tamanho do quadro, por cima de tudo: com mais de uma,
  /// revezam a cada [watermarkInterval] segundos do vídeo final.
  let watermarks: [CIImage]
  let watermarkInterval: Double
  let transition: Transition
  let renderSize: CGSize

  init(
    timeRange: CMTimeRange, trackID: CMPersistentTrackID, content: Content, overlays: [CIImage],
    watermarks: [CIImage], watermarkInterval: Double, transition: Transition, renderSize: CGSize
  ) {
    self.timeRange = timeRange
    self.trackID = trackID
    self.content = content
    self.overlays = overlays
    self.watermarks = watermarks
    self.watermarkInterval = watermarkInterval
    self.transition = transition
    self.renderSize = renderSize
    if case .video = content {
      requiredSourceTrackIDs = [NSNumber(value: trackID)]
    } else {
      requiredSourceTrackIDs = []
    }
  }

  /// A marca do instante [time] (segundos do vídeo final, não do trecho).
  func watermark(at time: Double) -> CIImage? {
    guard !watermarks.isEmpty else { return nil }
    guard watermarks.count > 1, watermarkInterval > 0 else { return watermarks[0] }
    let index = Int(max(time, 0) / watermarkInterval) % watermarks.count
    return watermarks[index]
  }
}

/// Desenha cada quadro com Core Image: enquadramento, filtro, selos e marca.
final class TimelineCompositor: NSObject, AVVideoCompositing {
  /// Sem gerência de cor: a matriz age sobre os valores como estão no vídeo,
  /// igual à prévia (`ColorFiltered`) e ao Android.
  nonisolated(unsafe) private static let context = CIContext(options: [
    .workingColorSpace: NSNull(), .outputColorSpace: NSNull(),
  ])

  /// BGRA dos dois lados: é o que o Core Image lê e escreve sem conversão.
  var sourcePixelBufferAttributes: [String: any Sendable]? {
    [kCVPixelBufferPixelFormatTypeKey as String: [kCVPixelFormatType_32BGRA]]
  }
  var requiredPixelBufferAttributesForRenderContext: [String: any Sendable] {
    [kCVPixelBufferPixelFormatTypeKey as String: [kCVPixelFormatType_32BGRA]]
  }

  func renderContextChanged(_ newRenderContext: AVVideoCompositionRenderContext) {}

  func startRequest(_ request: AVAsynchronousVideoCompositionRequest) {
    guard let output = request.renderContext.newPixelBuffer() else {
      request.finish(
        with: NSError(
          domain: "TimelineCompositor", code: 1,
          userInfo: [NSLocalizedDescriptionKey: "Sem memória para desenhar o quadro do vídeo."]))
      return
    }
    guard let instruction = request.videoCompositionInstruction as? TimelineInstruction else {
      // Instante fora dos trechos (não deveria acontecer): quadro preto em vez de abortar.
      Self.context.render(
        CIImage(color: .black).cropped(to: CGRect(origin: .zero, size: request.renderContext.size)), to: output)
      request.finish(withComposedVideoFrame: output)
      return
    }
    let bounds = CGRect(origin: .zero, size: instruction.renderSize)
    var image = CIImage(color: .black).cropped(to: bounds)
    let transition = instruction.transition
    let t = CMTimeSubtract(request.compositionTime, instruction.timeRange.start).seconds
    // Zoom de entrada: amplia pelo centro do quadro final (as bordas saem pelo corte).
    let scale = transition.zoom(at: t)
    let zoom = CGAffineTransform(translationX: -bounds.midX, y: -bounds.midY)
      .concatenating(CGAffineTransform(scaleX: scale, y: scale))
      .concatenating(CGAffineTransform(translationX: bounds.midX, y: bounds.midY))

    switch instruction.content {
    case .still(let still):
      image = (scale == 1 ? still : still.transformed(by: zoom)).composited(over: image)
    case .video(let transform, let sourceHeight, let filter):
      // Sem quadro de origem neste instante (acontece na borda de trecho
      // esticado): fica o fundo preto com selo e marca, em vez de abortar o vídeo.
      guard let source = request.sourceFrame(byTrackID: instruction.trackID) else { break }
      // Transform do AVFoundation (origem em cima) levado para o CI (origem embaixo):
      // vira a fonte, aplica, desvira no quadro final.
      let flipSource = CGAffineTransform(a: 1, b: 0, c: 0, d: -1, tx: 0, ty: sourceHeight)
      let flipOutput = CGAffineTransform(a: 1, b: 0, c: 0, d: -1, tx: 0, ty: bounds.height)
      var frame = CIImage(cvPixelBuffer: source)
        .transformed(by: flipSource.concatenating(transform).concatenating(flipOutput))
      if let filter { frame = filter.apply(frame) }
      if scale != 1 { frame = frame.transformed(by: zoom) }
      image = frame.cropped(to: bounds).composited(over: image)
    }
    // Fade antes dos selos e da marca: a troca escurece a jogada, não a marca.
    let k = transition.visibility(at: t, length: instruction.timeRange.duration.seconds)
    if k < 1 {
      let rest = transition.white ? 1 - k : 0
      image = image.applyingFilter(
        "CIColorMatrix",
        parameters: [
          "inputRVector": CIVector(x: k, y: 0, z: 0, w: 0), "inputGVector": CIVector(x: 0, y: k, z: 0, w: 0),
          "inputBVector": CIVector(x: 0, y: 0, z: k, w: 0), "inputAVector": CIVector(x: 0, y: 0, z: 0, w: 1),
          "inputBiasVector": CIVector(x: rest, y: rest, z: rest, w: 0),
        ])
    }
    for overlay in instruction.overlays {
      image = overlay.composited(over: image)
    }
    if let watermark = instruction.watermark(at: request.compositionTime.seconds) {
      image = watermark.composited(over: image)
    }

    Self.context.render(image.cropped(to: bounds), to: output, bounds: bounds, colorSpace: nil)
    request.finish(withComposedVideoFrame: output)
  }

  func cancelAllPendingVideoCompositionRequests() {}
}
