import AVFoundation
import UIKit

/// O quadro exato de um instante do vídeo, gravado em JPEG — o app congela a
/// imagem com ele (a transição de giro). Tolerância zero: é o quadro pedido,
/// não o quadro-chave mais próximo, e já vem na orientação de exibição.
enum FrameGrabber {
  static func frame(_ request: FrameRequest) async throws -> String {
    let asset = AVURLAsset(url: URL(fileURLWithPath: request.inputPath))
    let generator = AVAssetImageGenerator(asset: asset)
    generator.appliesPreferredTrackTransform = true
    generator.requestedTimeToleranceBefore = .zero
    generator.requestedTimeToleranceAfter = .zero
    if request.maxSide > 0 {
      generator.maximumSize = CGSize(width: Int(request.maxSide), height: Int(request.maxSide))
    }

    // O fim exato do arquivo não tem quadro: recua um pouco do último instante.
    let duration = try await asset.load(.duration)
    let last = CMTimeSubtract(duration, CMTime(value: 30, timescale: 1000))
    let time = CMTimeClampToRange(
      CMTime(value: max(request.timeMs, 0), timescale: 1000),
      range: CMTimeRange(start: .zero, end: CMTimeMaximum(last, .zero)))

    let image: CGImage
    do {
      if #available(iOS 16, *) {
        image = try await generator.image(at: time).image
      } else {
        image = try generator.copyCGImage(at: time, actualTime: nil)
      }
    } catch {
      throw PigeonError(code: "frame_failed", message: "Não foi possível ler o quadro do vídeo.", details: "\(error)")
    }
    guard let data = UIImage(cgImage: image).jpegData(compressionQuality: 0.92) else {
      throw PigeonError(code: "frame_failed", message: "Não foi possível ler o quadro do vídeo.", details: nil)
    }
    let url = URL(fileURLWithPath: request.outputPath)
    try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
    try data.write(to: url, options: .atomic)
    return request.outputPath
  }
}
