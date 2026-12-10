import AVFoundation
import Photos
import UIKit

/// Acabamento do highlight: recorte + câmera lenta (scaleTimeRange) + marca
/// d'água (camada Core Animation), exportado com AVAssetExportSession.
enum ClipExporter {
  static func export(_ request: ExportRequest) async throws -> ExportedClip {
    let asset = AVURLAsset(url: URL(fileURLWithPath: request.inputPath))
    guard let sourceVideo = try await asset.loadTracks(withMediaType: .video).first else {
      throw PigeonError(code: "export_failed", message: "Vídeo sem imagem.", details: nil)
    }
    let sourceAudio = try await asset.loadTracks(withMediaType: .audio).first

    let start = CMTime(value: request.trimStartMs, timescale: 1000)
    let end = CMTime(value: request.trimEndMs, timescale: 1000)
    guard end > start else { throw PigeonError(code: "invalid_range", message: "Recorte inválido.", details: nil) }
    let range = CMTimeRange(start: start, end: end)

    let composition = AVMutableComposition()
    guard
      let video = composition.addMutableTrack(withMediaType: .video, preferredTrackID: kCMPersistentTrackID_Invalid)
    else { throw PigeonError(code: "export_failed", message: "Falha ao montar o vídeo.", details: nil) }
    try video.insertTimeRange(range, of: sourceVideo, at: .zero)
    video.preferredTransform = try await sourceVideo.load(.preferredTransform)
    if let sourceAudio,
      let audio = composition.addMutableTrack(withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid)
    {
      try audio.insertTimeRange(range, of: sourceAudio, at: .zero)
    }

    // Câmera lenta: estica o trecho (já no tempo da composição, que começa em zero).
    if let slowStartMs = request.slowStartMs, let slowEndMs = request.slowEndMs {
      let s = max(slowStartMs, request.trimStartMs) - request.trimStartMs
      let e = min(slowEndMs, request.trimEndMs) - request.trimStartMs
      if e - s >= 100 {
        let factor = min(max(request.slowFactor, 0.1), 1)
        let slowRange = CMTimeRange(
          start: CMTime(value: s, timescale: 1000), end: CMTime(value: e, timescale: 1000))
        let stretched = CMTimeMultiplyByFloat64(slowRange.duration, multiplier: 1 / factor)
        composition.scaleTimeRange(slowRange, toDuration: stretched)
      }
    }

    // Tamanho final já com a rotação do arquivo aplicada.
    let natural = try await sourceVideo.load(.naturalSize)
    let transformed = CGRect(origin: .zero, size: natural).applying(video.preferredTransform)
    let renderSize = CGSize(width: abs(transformed.width), height: abs(transformed.height))
    let fps = try await sourceVideo.load(.nominalFrameRate)

    let videoComposition = AVMutableVideoComposition()
    videoComposition.renderSize = renderSize
    videoComposition.frameDuration = CMTime(value: 1, timescale: CMTimeScale(fps > 0 ? fps.rounded() : 30))
    let instruction = AVMutableVideoCompositionInstruction()
    instruction.timeRange = CMTimeRange(start: .zero, duration: composition.duration)
    let layerInstruction = AVMutableVideoCompositionLayerInstruction(assetTrack: video)
    layerInstruction.setTransform(video.preferredTransform, at: .zero)
    instruction.layerInstructions = [layerInstruction]
    videoComposition.instructions = [instruction]

    if let path = request.overlayPngPath, let image = UIImage(contentsOfFile: path)?.cgImage {
      videoComposition.animationTool = overlayTool(image: image, renderSize: renderSize)
    }

    try await write(composition: composition, videoComposition: videoComposition, to: request.outputPath)
    return ExportedClip(path: request.outputPath, durationMs: Int64(composition.duration.seconds * 1000))
  }

  /// Replay multiângulo: os clipes um depois do outro, cada um encaixado no
  /// quadro final sem cortar (faixa preta onde sobrar) — vertical e deitado
  /// podem se misturar.
  static func exportReplay(_ request: ReplayRequest) async throws -> ExportedClip {
    let renderSize = CGSize(width: CGFloat(request.width), height: CGFloat(request.height))
    let composition = AVMutableComposition()
    guard
      let video = composition.addMutableTrack(withMediaType: .video, preferredTrackID: kCMPersistentTrackID_Invalid)
    else { throw PigeonError(code: "export_failed", message: "Falha ao montar o vídeo.", details: nil) }
    let audio = composition.addMutableTrack(withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid)

    let layerInstruction = AVMutableVideoCompositionLayerInstruction(assetTrack: video)
    var cursor = CMTime.zero
    var fps: Float = 30
    for path in request.inputPaths {
      let asset = AVURLAsset(url: URL(fileURLWithPath: path))
      guard let sourceVideo = try await asset.loadTracks(withMediaType: .video).first else { continue }
      let duration = try await asset.load(.duration)
      let range = CMTimeRange(start: .zero, duration: duration)
      try video.insertTimeRange(range, of: sourceVideo, at: cursor)
      if let sourceAudio = try await asset.loadTracks(withMediaType: .audio).first {
        try? audio?.insertTimeRange(range, of: sourceAudio, at: cursor)
      }
      fps = max(fps, try await sourceVideo.load(.nominalFrameRate))

      // Rotação do arquivo + escala para caber + centralizado.
      let transform = try await sourceVideo.load(.preferredTransform)
      let natural = try await sourceVideo.load(.naturalSize)
      let oriented = CGRect(origin: .zero, size: natural).applying(transform)
      let size = CGSize(width: abs(oriented.width), height: abs(oriented.height))
      let scale = min(renderSize.width / size.width, renderSize.height / size.height)
      let fitted = transform
        .concatenating(CGAffineTransform(translationX: -oriented.minX, y: -oriented.minY))
        .concatenating(CGAffineTransform(scaleX: scale, y: scale))
        .concatenating(
          CGAffineTransform(
            translationX: (renderSize.width - size.width * scale) / 2,
            y: (renderSize.height - size.height * scale) / 2))
      layerInstruction.setTransform(fitted, at: cursor)
      cursor = CMTimeAdd(cursor, duration)
    }
    guard cursor > .zero else {
      throw PigeonError(code: "export_failed", message: "Nenhum ângulo pôde ser lido.", details: nil)
    }

    let videoComposition = AVMutableVideoComposition()
    videoComposition.renderSize = renderSize
    videoComposition.frameDuration = CMTime(value: 1, timescale: CMTimeScale(fps.rounded()))
    let instruction = AVMutableVideoCompositionInstruction()
    instruction.timeRange = CMTimeRange(start: .zero, duration: cursor)
    instruction.backgroundColor = UIColor.black.cgColor
    instruction.layerInstructions = [layerInstruction]
    videoComposition.instructions = [instruction]
    if let path = request.overlayPngPath, let image = UIImage(contentsOfFile: path)?.cgImage {
      videoComposition.animationTool = overlayTool(image: image, renderSize: renderSize)
    }

    try await write(composition: composition, videoComposition: videoComposition, to: request.outputPath)
    return ExportedClip(path: request.outputPath, durationMs: Int64(cursor.seconds * 1000))
  }

  private static func write(
    composition: AVComposition, videoComposition: AVVideoComposition, to outputPath: String
  ) async throws {
    let output = URL(fileURLWithPath: outputPath)
    try? FileManager.default.removeItem(at: output)
    try FileManager.default.createDirectory(at: output.deletingLastPathComponent(), withIntermediateDirectories: true)

    guard let session = AVAssetExportSession(asset: composition, presetName: AVAssetExportPresetHighestQuality) else {
      throw PigeonError(code: "export_failed", message: "Exportação indisponível.", details: nil)
    }
    session.outputURL = output
    session.outputFileType = .mp4
    session.videoComposition = videoComposition
    session.audioTimePitchAlgorithm = .spectral // som lento sem virar voz de robô
    session.shouldOptimizeForNetworkUse = true

    await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
      session.exportAsynchronously { cont.resume() }
    }
    guard session.status == .completed else {
      throw PigeonError(
        code: "export_failed", message: session.error?.localizedDescription ?? "Falha ao gerar o vídeo.", details: nil)
    }
  }

  /// A marca d'água no canto inferior direito, no tamanho em pixels do PNG.
  private static func overlayTool(image: CGImage, renderSize: CGSize) -> AVVideoCompositionCoreAnimationTool {
    let parent = CALayer()
    parent.frame = CGRect(origin: .zero, size: renderSize)
    let videoLayer = CALayer()
    videoLayer.frame = parent.frame
    parent.addSublayer(videoLayer)

    let width = CGFloat(image.width)
    let height = CGFloat(image.height)
    let mark = CALayer()
    mark.contents = premultiplied(image) ?? image
    mark.isOpaque = false
    mark.backgroundColor = UIColor.clear.cgColor
    mark.contentsGravity = .resizeAspect
    // Mesma margem do Android: 2,5% na horizontal, 3,5% na vertical. Origem embaixo à esquerda.
    mark.frame = CGRect(
      x: renderSize.width * 0.975 - width, y: renderSize.height * 0.035, width: width, height: height)
    parent.addSublayer(mark)

    return AVVideoCompositionCoreAnimationTool(postProcessingAsVideoLayer: videoLayer, in: parent)
  }

  /// Redesenha o PNG em sRGB com alfa pré-multiplicado. O compositor do
  /// AVFoundation não respeita bem todo formato de alfa que um PNG pode trazer
  /// e pinta o fundo transparente de preto.
  private static func premultiplied(_ image: CGImage) -> CGImage? {
    guard
      let context = CGContext(
        data: nil, width: image.width, height: image.height, bitsPerComponent: 8, bytesPerRow: 0,
        space: CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB(),
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
    else { return nil }
    context.clear(CGRect(x: 0, y: 0, width: image.width, height: image.height))
    context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
    return context.makeImage()
  }
}

enum GallerySaver {
  /// Salva em Fotos. O iOS não deixa escolher álbum sem acesso total à biblioteca,
  /// então pedimos só "adicionar" e o vídeo cai em Recentes.
  static func save(path: String) async throws {
    let status = await PHPhotoLibrary.requestAuthorization(for: .addOnly)
    guard status == .authorized || status == .limited else {
      throw PigeonError(code: "permission_denied", message: "Sem permissão para salvar em Fotos.", details: nil)
    }
    try await PHPhotoLibrary.shared().performChanges {
      PHAssetChangeRequest.creationRequestForAssetFromVideo(atFileURL: URL(fileURLWithPath: path))
    }
  }
}
