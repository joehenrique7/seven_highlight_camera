import AVFoundation
import CoreMedia

/// Monta o MP4 de um corte: vídeo em passthrough (sem recodificar), áudio PCM -> AAC.
enum ClipWriter {
  static func write(frames: [EncodedFrame], audio: [PcmChunk], to url: URL) async throws {
    guard let first = frames.first, let last = frames.last,
      let videoFormat = CMSampleBufferGetFormatDescription(first.sample)
    else { throw PigeonError(code: "empty_buffer", message: "Nada para gravar.", details: nil) }

    try? FileManager.default.removeItem(at: url)
    try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)

    let writer = try AVAssetWriter(outputURL: url, fileType: .mp4)
    let videoInput = AVAssetWriterInput(mediaType: .video, outputSettings: nil, sourceFormatHint: videoFormat)
    videoInput.expectsMediaDataInRealTime = false
    writer.add(videoInput)

    var audioInput: AVAssetWriterInput?
    var audioSamples: [CMSampleBuffer] = []
    if let format = audio.first?.format {
      let input = AVAssetWriterInput(
        mediaType: .audio,
        outputSettings: [
          AVFormatIDKey: kAudioFormatMPEG4AAC,
          AVSampleRateKey: format.mSampleRate,
          AVNumberOfChannelsKey: format.mChannelsPerFrame,
          AVEncoderBitRateKey: 128_000,
        ])
      input.expectsMediaDataInRealTime = false
      if writer.canAdd(input) {
        writer.add(input)
        audioInput = input
        audioSamples = audio.compactMap(makeSample)
      }
    }

    // Áudio de antes do primeiro quadro fica de fora (o corte começa no quadro-chave).
    audioSamples = audioSamples.filter { CMSampleBufferGetPresentationTimeStamp($0) >= first.pts }

    let clock = Date()
    NSLog("[highlight] gravando arquivo: %ld quadros, %ld blocos de áudio", frames.count, audioSamples.count)

    guard writer.startWriting() else {
      throw PigeonError(code: "write_failed", message: writer.error?.localizedDescription, details: nil)
    }
    writer.startSession(atSourceTime: first.pts)

    // Cada entrada é alimentada quando o próprio writer pede (padrão da Apple):
    // ele decide a intercalação entre áudio e vídeo, então uma não trava a outra.
    var feeds: [(AVAssetWriterInput, [CMSampleBuffer])] = [(videoInput, frames.map(\.sample))]
    if let audioInput { feeds.append((audioInput, audioSamples)) }
    let queue = DispatchQueue(label: "highlight.writer")

    let fed = await completes(within: 8) { done in
      let group = DispatchGroup()
      for (input, samples) in feeds {
        group.enter()
        let finish = Once()
        var index = 0
        input.requestMediaDataWhenReady(on: queue) {
          while input.isReadyForMoreMediaData {
            guard index < samples.count, writer.status == .writing, input.append(samples[index]) else {
              finish.run {
                input.markAsFinished()
                group.leave()
              }
              return
            }
            index += 1
          }
        }
      }
      group.notify(queue: queue, execute: done)
    }
    NSLog("[highlight] amostras entregues em %.2fs (ok: %ld, status: %ld)", Date().timeIntervalSince(clock), fed ? 1 : 0, writer.status.rawValue)

    if writer.status == .failed {
      throw PigeonError(code: "write_failed", message: writer.error?.localizedDescription, details: nil)
    }
    guard fed else {
      writer.cancelWriting()
      throw PigeonError(code: "write_timeout", message: "Não foi possível gravar o highlight (entrega).", details: nil)
    }

    writer.endSession(atSourceTime: last.pts)
    let finished = await completes(within: 8) { done in writer.finishWriting(completionHandler: done) }
    NSLog("[highlight] arquivo fechado em %.2fs (ok: %ld, status: %ld)", Date().timeIntervalSince(clock), finished ? 1 : 0, writer.status.rawValue)

    guard finished else {
      writer.cancelWriting()
      throw PigeonError(code: "write_timeout", message: "Não foi possível gravar o highlight (fechamento).", details: nil)
    }
    if writer.status != .completed {
      throw PigeonError(code: "write_failed", message: writer.error?.localizedDescription, details: nil)
    }
  }

  /// Roda [start] e espera ele chamar `done`; devolve false se passar do prazo.
  private static func completes(within seconds: Double, _ start: (@escaping () -> Void) -> Void) async -> Bool {
    await withCheckedContinuation { (cont: CheckedContinuation<Bool, Never>) in
      let once = Once()
      start { once.run { cont.resume(returning: true) } }
      DispatchQueue.global().asyncAfter(deadline: .now() + seconds) {
        once.run { cont.resume(returning: false) }
      }
    }
  }

  /// Recria um CMSampleBuffer a partir do PCM copiado.
  private static func makeSample(_ chunk: PcmChunk) -> CMSampleBuffer? {
    var asbd = chunk.format
    var format: CMAudioFormatDescription?
    guard
      CMAudioFormatDescriptionCreate(
        allocator: kCFAllocatorDefault, asbd: &asbd, layoutSize: 0, layout: nil, magicCookieSize: 0,
        magicCookie: nil, extensions: nil, formatDescriptionOut: &format) == noErr,
      let format
    else { return nil }

    var block: CMBlockBuffer?
    guard
      CMBlockBufferCreateWithMemoryBlock(
        allocator: kCFAllocatorDefault, memoryBlock: nil, blockLength: chunk.data.count,
        blockAllocator: kCFAllocatorDefault, customBlockSource: nil, offsetToData: 0,
        dataLength: chunk.data.count, flags: 0, blockBufferOut: &block) == noErr,
      let block
    else { return nil }
    let copied = chunk.data.withUnsafeBytes { raw -> OSStatus in
      guard let base = raw.baseAddress else { return -1 }
      return CMBlockBufferReplaceDataBytes(
        with: base, blockBuffer: block, offsetIntoDestination: 0, dataLength: chunk.data.count)
    }
    guard copied == noErr, asbd.mBytesPerFrame > 0 else { return nil }

    var sample: CMSampleBuffer?
    let frames = chunk.data.count / Int(asbd.mBytesPerFrame)
    guard
      CMAudioSampleBufferCreateReadyWithPacketDescriptions(
        allocator: kCFAllocatorDefault, dataBuffer: block, formatDescription: format,
        sampleCount: frames, presentationTimeStamp: chunk.pts, packetDescriptions: nil,
        sampleBufferOut: &sample) == noErr
    else { return nil }
    return sample
  }
}

/// Executa o bloco uma vez só, venha de qual fila vier.
private final class Once: @unchecked Sendable {
  private let lock = NSLock()
  private var done = false

  func run(_ body: () -> Void) {
    let first = lock.locked { () -> Bool in
      if done { return false }
      done = true
      return true
    }
    if first { body() }
  }
}
