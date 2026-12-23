import Flutter
import UIKit

/// Ponte Pigeon -> [HighlightRecorder].
public class SevenHighlightCameraPlugin: NSObject, FlutterPlugin, HighlightCameraHostApi {
  private let recorder: HighlightRecorder
  private let trigger: HardwareTrigger
  private let watch: WatchLink

  init(registrar: FlutterPluginRegistrar) {
    let events = HighlightCameraEventsApi(binaryMessenger: registrar.messenger())
    recorder = HighlightRecorder(textures: registrar.textures()) { code, message in
      Task { @MainActor in try? await events.onError(code: code, message: message) }
    }
    trigger = HardwareTrigger {
      Task { @MainActor in try? await events.onHardwareTrigger() }
    }
    watch = WatchLink(
      onAction: { action, reply in
        Task { @MainActor in
          let accepted = (try? await events.onWatchAction(action: action)) ?? false
          reply(accepted)
        }
      },
      onReachability: { reachable in
        Task { @MainActor in try? await events.onWatchReachability(reachable: reachable) }
      }
    )
    super.init()
    watch.activate()
  }

  public static func register(with registrar: FlutterPluginRegistrar) {
    let instance = SevenHighlightCameraPlugin(registrar: registrar)
    HighlightCameraHostApiSetup.setUp(binaryMessenger: registrar.messenger(), api: instance)
  }

  // Com o celular no tripé, a tela não pode apagar: a câmera pararia junto.
  func open(config: CameraConfig) async throws -> CameraSession {
    let session = try await recorder.open(config)
    await MainActor.run { UIApplication.shared.isIdleTimerDisabled = true }
    return session
  }

  func close() async throws {
    recorder.close()
    await MainActor.run { UIApplication.shared.isIdleTimerDisabled = false }
  }

  func setBufferSeconds(seconds: Int64) throws {
    recorder.setBufferSeconds(seconds)
  }

  func bufferedMs() throws -> Int64 {
    recorder.bufferedMs()
  }

  func capture(request: CaptureRequest) async throws -> CapturedClip {
    try await recorder.capture(request)
  }

  func export(request: ExportRequest) async throws -> ExportedClip {
    try await ClipExporter.export(request)
  }

  func exportTimeline(request: TimelineRequest) async throws -> ExportedClip {
    try await TimelineExporter.export(request)
  }

  func frameAt(request: FrameRequest) async throws -> String {
    try await FrameGrabber.frame(request)
  }

  func saveToGallery(path: String, album: String) async throws {
    try await GallerySaver.save(path: path)
  }

  func setHardwareTriggerEnabled(enabled: Bool) throws {
    let trigger = trigger
    Task { @MainActor in trigger.setEnabled(enabled) }
  }

  func setWatchLinkEnabled(enabled: Bool) throws {
    watch.setEnabled(enabled)
  }

  func updateWatchState(state: WatchState) throws {
    watch.update(state)
  }

  /// Interface `.landscapeRight` = botão/home à direita = aparelho girado no
  /// sentido anti-horário, que é o nosso `.landscape`.
  func currentOrientation() throws -> CaptureOrientation {
    let scene = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first
    switch scene?.interfaceOrientation {
    case .landscapeRight: return .landscape
    case .landscapeLeft: return .landscapeRight
    default: return .portrait
    }
  }
}
