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

    guard writer.startWriting() else {
      throw PigeonError(code: "write_failed", message: writer.error?.localizedDescription, details: nil)
    }
    writer.startSession(atSourceTime: first.pts)

    // Intercalado por tempo, esperando cada entrada aceitar mais dados.
    var v = 0
    var a = 0
    while v < frames.count || (audioInput != nil && a < audioSamples.count) {
      let nextAudioFirst =
        audioInput != nil && a < audioSamples.count
        && (v >= frames.count || CMSampleBufferGetPresentationTimeStamp(audioSamples[a]) <= frames[v].pts)
      if nextAudioFirst, let input = audioInput {
        while !input.isReadyForMoreMediaData { try await Task.sleep(nanoseconds: 2_000_000) }
        let pts = CMSampleBufferGetPresentationTimeStamp(audioSamples[a])
        if pts >= first.pts { input.append(audioSamples[a]) }
        a += 1
      } else {
        while !videoInput.isReadyForMoreMediaData { try await Task.sleep(nanoseconds: 2_000_000) }
        videoInput.append(frames[v].sample)
        v += 1
      }
      if writer.status == .failed {
        throw PigeonError(code: "write_failed", message: writer.error?.localizedDescription, details: nil)
      }
    }

    videoInput.markAsFinished()
    audioInput?.markAsFinished()
    writer.endSession(atSourceTime: last.pts)
    await writer.finishWriting()
    if writer.status != .completed {
      throw PigeonError(code: "write_failed", message: writer.error?.localizedDescription, details: nil)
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
