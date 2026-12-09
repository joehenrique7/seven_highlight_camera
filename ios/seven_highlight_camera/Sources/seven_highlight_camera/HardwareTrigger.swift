import AVKit
import UIKit

/// Botões de volume (e controles Bluetooth de selfie, que se apresentam como
/// "volume +") disparando o highlight. Usa a API oficial de apps de câmera,
/// AVCaptureEventInteraction (iOS 17.2+): exige uma AVCaptureSession rodando e
/// impede o volume de mudar enquanto está ativa. Abaixo de 17.2, fica sem.
final class HardwareTrigger {
  private var interaction: AnyObject?
  private let onTrigger: () -> Void

  init(onTrigger: @escaping () -> Void) {
    self.onTrigger = onTrigger
  }

  @MainActor
  func setEnabled(_ enabled: Bool) {
    guard #available(iOS 17.2, *) else { return }
    if enabled {
      guard interaction == nil, let view = Self.rootView() else { return }
      let handler = onTrigger
      let created = AVCaptureEventInteraction { event in
        if event.phase == .began { handler() }
      }
      view.addInteraction(created)
      interaction = created
    } else if let current = interaction as? AVCaptureEventInteraction {
      current.view?.removeInteraction(current)
      interaction = nil
    }
  }

  @MainActor
  private static func rootView() -> UIView? {
    UIApplication.shared.connectedScenes
      .compactMap { $0 as? UIWindowScene }
      .flatMap(\.windows)
      .first(where: \.isKeyWindow)?
      .rootViewController?.view
  }
}
