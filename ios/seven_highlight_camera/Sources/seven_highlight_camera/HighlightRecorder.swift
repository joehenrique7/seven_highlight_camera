import AVFoundation
import Flutter
import VideoToolbox

/// Gravação contínua no iOS: AVCaptureSession entrega BGRA já girado na
/// orientação da gravação; cada quadro vai para o preview (FlutterTexture) e para
/// um VTCompressionSession H.264, cuja saída enche o [HighlightRingBuffer].
final class HighlightRecorder: NSObject, FlutterTexture,
  AVCaptureVideoDataOutputSampleBufferDelegate, AVCaptureAudioDataOutputSampleBufferDelegate
{
  private let textures: FlutterTextureRegistry
  private let onError: (String, String) -> Void

  private let session = AVCaptureSession()
  private let videoQueue = DispatchQueue(label: "highlight.video")
  private let audioQueue = DispatchQueue(label: "highlight.audio")
  private var textureId: Int64 = 0

  private let pixelLock = NSLock()
  private var latestPixelBuffer: CVPixelBuffer?

  private var compression: VTCompressionSession?
  private var bitrate = 12_000_000
  private var fps = 30
  private var buffer = HighlightRingBuffer(keepSeconds: 15)
  private var observers: [NSObjectProtocol] = []
  private(set) var isOpen = false

  init(textures: FlutterTextureRegistry, onError: @escaping (String, String) -> Void) {
    self.textures = textures
    self.onError = onError
  }

  // MARK: - ciclo de vida

  func open(_ config: CameraConfig) async throws -> CameraSession {
    close()
    buffer = HighlightRingBuffer(keepSeconds: Double(config.bufferSeconds))
    bitrate = Int(config.videoBitrate)

    let position: AVCaptureDevice.Position = config.lens == .front ? .front : .back
    guard
      let device = AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: position)
    else { throw PigeonError(code: "no_camera", message: "Nenhuma câmera disponível.", details: nil) }

    session.beginConfiguration()
    session.sessionPreset = .inputPriority

    let input = try AVCaptureDeviceInput(device: device)
    guard session.canAddInput(input) else {
      session.commitConfiguration()
      throw PigeonError(code: "session_failed", message: "Não foi possível usar a câmera.", details: nil)
    }
    session.addInput(input)

    let videoOutput = AVCaptureVideoDataOutput()
    videoOutput.videoSettings = [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA]
    videoOutput.alwaysDiscardsLateVideoFrames = true
    videoOutput.setSampleBufferDelegate(self, queue: videoQueue)
    if session.canAddOutput(videoOutput) { session.addOutput(videoOutput) }

    if config.enableAudio, let mic = AVCaptureDevice.default(for: .audio),
      let micInput = try? AVCaptureDeviceInput(device: mic), session.canAddInput(micInput)
    {
      session.addInput(micInput)
      let audioOutput = AVCaptureAudioDataOutput()
      audioOutput.setSampleBufferDelegate(self, queue: audioQueue)
      if session.canAddOutput(audioOutput) { session.addOutput(audioOutput) }
    }

    fps = try configureFormat(device, config)

    if let connection = videoOutput.connection(with: .video) {
      // Paisagem = aparelho girado no sentido anti-horário; paisagem à direita,
      // no horário (mesma convenção do Android).
      if #available(iOS 17.0, *) {
        let angle: CGFloat
        switch config.orientation {
        case .portrait: angle = 90
        case .landscape: angle = 0
        case .landscapeRight: angle = 180
        }
        if connection.isVideoRotationAngleSupported(angle) { connection.videoRotationAngle = angle }
      } else if connection.isVideoOrientationSupported {
        switch config.orientation {
        case .portrait: connection.videoOrientation = .portrait
        case .landscape: connection.videoOrientation = .landscapeRight
        case .landscapeRight: connection.videoOrientation = .landscapeLeft
        }
      }
      if position == .front, connection.isVideoMirroringSupported {
        connection.isVideoMirrored = true
      }
      if connection.isVideoStabilizationSupported {
        connection.preferredVideoStabilizationMode = .standard
      }
    }
    session.commitConfiguration()

    textureId = textures.register(self)
    observeInterruptions()
    isOpen = true
    await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
      videoQueue.async {
        self.session.startRunning()
        cont.resume()
      }
    }

    let dims = CMVideoFormatDescriptionGetDimensions(device.activeFormat.formatDescription)
    let portrait = config.orientation == .portrait
    // Os quadros já chegam girados: o preview não precisa de rotação no Dart.
    return CameraSession(
      textureId: textureId,
      previewWidth: Int64(portrait ? dims.height : dims.width),
      previewHeight: Int64(portrait ? dims.width : dims.height),
      previewQuarterTurns: 0,
      fps: Int64(fps))
  }

  func close() {
    guard isOpen else { return }
    isOpen = false
    observers.forEach(NotificationCenter.default.removeObserver)
    observers = []
    videoQueue.sync {
      if session.isRunning { session.stopRunning() }
      session.beginConfiguration()
      session.inputs.forEach(session.removeInput)
      session.outputs.forEach(session.removeOutput)
      session.commitConfiguration()
      if let compression {
        VTCompressionSessionInvalidate(compression)
      }
      compression = nil
    }
    textures.unregisterTexture(textureId)
    pixelLock.locked { latestPixelBuffer = nil }
    buffer.clear()
  }

  func setBufferSeconds(_ seconds: Int64) {
    buffer.keepSeconds = Double(seconds)
  }

  func bufferedMs() -> Int64 { Int64(buffer.bufferedSeconds * 1000) }

  // MARK: - corte

  func capture(_ request: CaptureRequest) async throws -> CapturedClip {
    guard isOpen else { throw PigeonError(code: "closed", message: "A câmera não está aberta.", details: nil) }

    // Relógio de parede -> relógio da captura (host time).
    let offset = Date().timeIntervalSince1970 - Self.hostNow()
    let end = Double(request.endEpochMs) / 1000 - offset
    let start = end - Double(request.durationMs) / 1000

    let clock = Date()
    NSLog("[highlight] corte pedido: %.1fs, fim em %.2fs", Double(request.durationMs) / 1000, end - Self.hostNow())
    let deadline = Date().addingTimeInterval(max(0, end - Self.hostNow()) + 3)
    while (buffer.newestSeconds ?? -.infinity) < end, Date() < deadline, isOpen {
      try await Task.sleep(nanoseconds: 30_000_000)
    }

    let (frames, audio) = buffer.slice(start: start, end: end)
    NSLog(
      "[highlight] buffer lido em %.2fs: %ld quadros, %ld blocos de áudio, buffer com %.1fs",
      Date().timeIntervalSince(clock), frames.count, audio.count, buffer.bufferedSeconds)
    guard frames.count >= 2, let first = frames.first, let last = frames.last,
      let format = CMSampleBufferGetFormatDescription(first.sample)
    else {
      throw PigeonError(code: "empty_buffer", message: "Ainda não há vídeo suficiente para o corte.", details: nil)
    }

    try await ClipWriter.write(frames: frames, audio: audio, to: URL(fileURLWithPath: request.outputPath))

    let dims = CMVideoFormatDescriptionGetDimensions(format)
    return CapturedClip(
      path: request.outputPath,
      durationMs: Int64((last.pts.seconds - first.pts.seconds) * 1000),
      width: Int64(dims.width),
      height: Int64(dims.height),
      fps: Int64(fps),
      startEpochMs: Int64((first.pts.seconds + offset) * 1000))
  }

  // MARK: - FlutterTexture

  func copyPixelBuffer() -> Unmanaged<CVPixelBuffer>? {
    pixelLock.locked { latestPixelBuffer.map { Unmanaged.passRetained($0) } }
  }

  // MARK: - delegates de captura

  func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer, from connection: AVCaptureConnection) {
    if output is AVCaptureAudioDataOutput {
      storeAudio(sampleBuffer)
      return
    }
    guard let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
    pixelLock.locked { latestPixelBuffer = pixelBuffer }
    textures.textureFrameAvailable(textureId)
    encode(pixelBuffer, pts: CMSampleBufferGetPresentationTimeStamp(sampleBuffer))
  }

  private func storeAudio(_ sampleBuffer: CMSampleBuffer) {
    guard let formatDesc = CMSampleBufferGetFormatDescription(sampleBuffer),
      let asbd = CMAudioFormatDescriptionGetStreamBasicDescription(formatDesc)?.pointee,
      asbd.mFormatID == kAudioFormatLinearPCM,
      let block = CMSampleBufferGetDataBuffer(sampleBuffer)
    else { return }
    let length = CMBlockBufferGetDataLength(block)
    var data = Data(count: length)
    let status = data.withUnsafeMutableBytes { raw -> OSStatus in
      guard let base = raw.baseAddress else { return -1 }
      return CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: length, destination: base)
    }
    guard status == noErr else { return }
    buffer.add(audio: PcmChunk(data: data, pts: CMSampleBufferGetPresentationTimeStamp(sampleBuffer), format: asbd))
  }

  // MARK: - encoder

  private func encode(_ pixelBuffer: CVPixelBuffer, pts: CMTime) {
    if compression == nil {
      compression = makeCompressionSession(
        width: Int32(CVPixelBufferGetWidth(pixelBuffer)), height: Int32(CVPixelBufferGetHeight(pixelBuffer)))
    }
    guard let compression else { return }
    VTCompressionSessionEncodeFrame(
      compression, imageBuffer: pixelBuffer, presentationTimeStamp: pts, duration: .invalid,
      frameProperties: nil, infoFlagsOut: nil
    ) { [weak self] status, _, sample in
      guard status == noErr, let sample, let self else { return }
      let attachments = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: false) as? [[CFString: Any]]
      let notSync = attachments?.first?[kCMSampleAttachmentKey_NotSync] as? Bool ?? false
      self.buffer.add(
        frame: EncodedFrame(sample: sample, pts: CMSampleBufferGetPresentationTimeStamp(sample), isKeyFrame: !notSync))
    }
  }

  private func makeCompressionSession(width: Int32, height: Int32) -> VTCompressionSession? {
    var session: VTCompressionSession?
    let status = VTCompressionSessionCreate(
      allocator: kCFAllocatorDefault, width: width, height: height, codecType: kCMVideoCodecType_H264,
      encoderSpecification: nil, imageBufferAttributes: nil, compressedDataAllocator: nil,
      outputCallback: nil, refcon: nil, compressionSessionOut: &session)
    guard status == noErr, let session else {
      onError("encoder", "Não foi possível iniciar o encoder de vídeo (\(status)).")
      return nil
    }
    VTSessionSetProperty(session, key: kVTCompressionPropertyKey_RealTime, value: kCFBooleanTrue)
    VTSessionSetProperty(session, key: kVTCompressionPropertyKey_ProfileLevel, value: kVTProfileLevel_H264_High_AutoLevel)
    // Sem B-frames: pts == dts, e o corte em passthrough fica trivial.
    VTSessionSetProperty(session, key: kVTCompressionPropertyKey_AllowFrameReordering, value: kCFBooleanFalse)
    VTSessionSetProperty(session, key: kVTCompressionPropertyKey_AverageBitRate, value: bitrate as CFNumber)
    VTSessionSetProperty(session, key: kVTCompressionPropertyKey_ExpectedFrameRate, value: fps as CFNumber)
    // Um quadro-chave por segundo: é de onde um corte pode começar.
    VTSessionSetProperty(session, key: kVTCompressionPropertyKey_MaxKeyFrameIntervalDuration, value: 1 as CFNumber)
    VTSessionSetProperty(session, key: kVTCompressionPropertyKey_MaxKeyFrameInterval, value: fps as CFNumber)
    VTCompressionSessionPrepareToEncodeFrames(session)
    return session
  }

  // MARK: - formato

  /// Formato mais próximo do pedido que sustenta o fps alvo (cai para 30 se não houver).
  private func configureFormat(_ device: AVCaptureDevice, _ config: CameraConfig) throws -> Int {
    let target = Int(config.targetFps)
    let wanted = Int(config.targetWidth * config.targetHeight)

    func best(for fps: Int) -> AVCaptureDevice.Format? {
      device.formats
        .filter { f in f.videoSupportedFrameRateRanges.contains { $0.maxFrameRate >= Double(fps) } }
        .filter { CMVideoFormatDescriptionGetDimensions($0.formatDescription).width <= 3840 }
        .min { a, b in
          let da = CMVideoFormatDescriptionGetDimensions(a.formatDescription)
          let db = CMVideoFormatDescriptionGetDimensions(b.formatDescription)
          return abs(Int(da.width) * Int(da.height) - wanted) < abs(Int(db.width) * Int(db.height) - wanted)
        }
    }

    for fps in Array(Set([target, 30])).sorted(by: >) {
      guard let format = best(for: fps) else { continue }
      try device.lockForConfiguration()
      device.activeFormat = format
      let duration = CMTime(value: 1, timescale: CMTimeScale(fps))
      device.activeVideoMinFrameDuration = duration
      device.activeVideoMaxFrameDuration = duration
      if device.isFocusModeSupported(.continuousAutoFocus) { device.focusMode = .continuousAutoFocus }
      device.unlockForConfiguration()
      return fps
    }
    return 30
  }

  // MARK: - interrupções

  private func observeInterruptions() {
    let center = NotificationCenter.default
    observers.append(
      center.addObserver(forName: .AVCaptureSessionWasInterrupted, object: session, queue: .main) { [weak self] _ in
        self?.onError("interrupted", "A câmera foi interrompida.")
      })
    observers.append(
      center.addObserver(forName: .AVCaptureSessionRuntimeError, object: session, queue: .main) { [weak self] note in
        let error = note.userInfo?[AVCaptureSessionErrorKey] as? Error
        self?.onError("camera_error", error?.localizedDescription ?? "Erro na câmera.")
      })
  }

  private static func hostNow() -> Double {
    CMClockGetTime(CMClockGetHostTimeClock()).seconds
  }
}
