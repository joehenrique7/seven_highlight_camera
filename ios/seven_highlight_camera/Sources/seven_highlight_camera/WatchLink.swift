import Foundation
import WatchConnectivity

/// Conversa com o app do Apple Watch (WatchConnectivity).
///
/// O relógio é só um controle: manda o toque e as escolhas, e mostra o estado
/// que o iPhone empurra. Quem decide se o toque vira lance é o Dart.
///
/// Contrato (dicionários de plist, os mesmos do app do relógio em
/// `atletadovolei_app/ios/AtletaWatch/PhoneLink.swift`):
/// - relógio → iPhone, `sendMessage` com resposta:
///   `["action": "capture", "epochMs": Int64]`,
///   `["action": "duration", "seconds": Int]`, `["action": "pause"]`.
///   Resposta: `["ok": Bool]`, mais `["reason": "closed"]` quando a gravação
///   não está aberta.
/// - iPhone → relógio: `updateApplicationContext(estado)` sempre (o relógio lê
///   ao abrir) e, se ele estiver aberto, `sendMessage(["state": estado])` para
///   chegar na hora. Chaves do estado em [encode].
final class WatchLink: NSObject, WCSessionDelegate {
  typealias ActionHandler = (WatchAction, @escaping (Bool) -> Void) -> Void

  private let onAction: ActionHandler
  private let onReachability: (Bool) -> Void

  /// Lidos e escritos só na main.
  private var enabled = false
  private var lastState: [String: Any] = ["recording": false]

  init(onAction: @escaping ActionHandler, onReachability: @escaping (Bool) -> Void) {
    self.onAction = onAction
    self.onReachability = onReachability
    super.init()
  }

  /// Ativa a sessão cedo (no registro do plugin): se o relógio acordar o
  /// iPhone com um toque, a resposta "gravação fechada" ainda chega.
  func activate() {
    guard WCSession.isSupported() else { return }
    let session = WCSession.default
    session.delegate = self
    session.activate()
  }

  func setEnabled(_ enabled: Bool) {
    onMain {
      self.enabled = enabled
      if !enabled { self.push(["recording": false]) }
    }
  }

  func update(_ state: WatchState) {
    let encoded = Self.encode(state)
    onMain {
      guard self.enabled else { return }
      self.push(encoded)
    }
  }

  static func encode(_ state: WatchState) -> [String: Any] {
    [
      "recording": state.recording,
      "ready": state.ready,
      "paused": state.paused,
      "bufferSeconds": Int(state.bufferSeconds),
      "bufferedSeconds": Int(state.bufferedSeconds),
      "bufferOptions": state.bufferOptions.map { Int($0) },
      "captured": Int(state.captured),
      "generating": Int(state.generating),
      "matchTimeMs": Int(state.matchTimeMs),
      // O relógio continua o cronômetro a partir daqui.
      "sentAtMs": Int(Date().timeIntervalSince1970 * 1000),
      "multicam": state.multicam,
      "language": state.language,
    ]
  }

  // MARK: - Envio

  private func push(_ state: [String: Any]) {
    lastState = state
    guard WCSession.isSupported() else { return }
    let session = WCSession.default
    guard session.activationState == .activated, session.isPaired, session.isWatchAppInstalled else { return }
    try? session.updateApplicationContext(state)
    if session.isReachable {
      session.sendMessage(["state": state], replyHandler: nil, errorHandler: nil)
    }
  }

  // MARK: - Recebimento

  private func handle(_ message: [String: Any], reply: @escaping ([String: Any]) -> Void) {
    guard let action = Self.decode(message) else {
      reply(["ok": false])
      return
    }
    onMain {
      guard self.enabled else {
        reply(["ok": false, "reason": "closed"])
        return
      }
      self.onAction(action) { accepted in reply(["ok": accepted]) }
    }
  }

  static func decode(_ message: [String: Any]) -> WatchAction? {
    switch message["action"] as? String {
    case "capture":
      let epoch = (message["epochMs"] as? NSNumber)?.int64Value
      return WatchAction(kind: .capture, epochMs: epoch)
    case "duration":
      guard let seconds = (message["seconds"] as? NSNumber)?.int64Value else { return nil }
      return WatchAction(kind: .setBufferSeconds, seconds: seconds)
    case "pause":
      return WatchAction(kind: .togglePause)
    default:
      return nil
    }
  }

  private func onMain(_ work: @escaping () -> Void) {
    if Thread.isMainThread { work() } else { DispatchQueue.main.async(execute: work) }
  }

  // MARK: - WCSessionDelegate (chamado fora da main)

  func session(_ session: WCSession, activationDidCompleteWith state: WCSessionActivationState, error: Error?) {
    guard state == .activated else { return }
    let reachable = session.isReachable
    onMain {
      self.push(self.lastState)
      if self.enabled { self.onReachability(reachable) }
    }
  }

  func sessionReachabilityDidChange(_ session: WCSession) {
    let reachable = session.isReachable
    onMain {
      // Relógio abriu agora: manda o estado sem esperar a próxima mudança.
      if reachable { self.push(self.lastState) }
      if self.enabled { self.onReachability(reachable) }
    }
  }

  func session(_ session: WCSession, didReceiveMessage message: [String: Any], replyHandler: @escaping ([String: Any]) -> Void) {
    handle(message, reply: replyHandler)
  }

  func session(_ session: WCSession, didReceiveMessage message: [String: Any]) {
    handle(message) { _ in }
  }

  func sessionDidBecomeInactive(_ session: WCSession) {}

  /// Troca de relógio: a sessão precisa ser reativada para o novo.
  func sessionDidDeactivate(_ session: WCSession) {
    session.activate()
  }
}
