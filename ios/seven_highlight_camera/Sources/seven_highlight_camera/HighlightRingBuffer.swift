import CoreMedia
import Foundation

/// Um quadro H.264 já comprimido, como saiu do VideoToolbox.
struct EncodedFrame {
  let sample: CMSampleBuffer
  let pts: CMTime
  let isKeyFrame: Bool
}

/// PCM copiado do microfone — não seguramos os buffers da captura, que vêm de um pool pequeno.
struct PcmChunk {
  let data: Data
  let pts: CMTime
  let format: AudioStreamBasicDescription
}

/// Últimos segundos de vídeo comprimido + PCM. Mesma regra do Android: o corte
/// começa sempre num quadro-chave (um por segundo), então guardamos um GOP a mais.
final class HighlightRingBuffer {
  private let lock = NSLock()
  private var frames: [EncodedFrame] = []
  private var audio: [PcmChunk] = []
  private var _keepSeconds: Double

  init(keepSeconds: Double) {
    _keepSeconds = keepSeconds
  }

  var keepSeconds: Double {
    get { lock.locked { _keepSeconds } }
    set { lock.locked { _keepSeconds = newValue } }
  }

  func add(frame: EncodedFrame) {
    lock.locked {
      frames.append(frame)
      if frame.isKeyFrame { trimVideo(newest: frame.pts.seconds) }
    }
  }

  func add(audio chunk: PcmChunk) {
    lock.locked {
      audio.append(chunk)
      let cutoff = chunk.pts.seconds - _keepSeconds - 2
      if let drop = audio.firstIndex(where: { $0.pts.seconds >= cutoff }), drop > 0 {
        audio.removeFirst(drop)
      }
    }
  }

  var newestSeconds: Double? { lock.locked { frames.last?.pts.seconds } }

  var bufferedSeconds: Double {
    lock.locked {
      guard let first = frames.first, let last = frames.last else { return 0 }
      return last.pts.seconds - first.pts.seconds
    }
  }

  func clear() {
    lock.locked {
      frames.removeAll()
      audio.removeAll()
    }
  }

  func slice(start: Double, end: Double) -> ([EncodedFrame], [PcmChunk]) {
    lock.locked {
      var firstIndex: Int?
      for (i, f) in frames.enumerated() where f.isKeyFrame && (f.pts.seconds <= start || firstIndex == nil) {
        firstIndex = i
      }
      guard let from = firstIndex else { return ([], []) }
      var video: [EncodedFrame] = []
      for f in frames[from...] {
        if f.pts.seconds > end { break }
        video.append(f)
      }
      guard let a = video.first?.pts.seconds, let b = video.last?.pts.seconds else { return ([], []) }
      let pcm = audio.filter { $0.pts.seconds >= a - 0.1 && $0.pts.seconds <= b }
      return (video, pcm)
    }
  }

  private func trimVideo(newest: Double) {
    let cutoff = newest - _keepSeconds
    while true {
      guard let nextKey = frames.indices.dropFirst().first(where: { frames[$0].isKeyFrame }),
        frames[nextKey].pts.seconds <= cutoff
      else { return }
      frames.removeFirst(nextKey)
    }
  }
}

extension NSLock {
  /// `withLock` do Foundation só existe a partir do iOS 16.
  @discardableResult
  func locked<T>(_ body: () throws -> T) rethrows -> T {
    lock()
    defer { unlock() }
    return try body()
  }
}
