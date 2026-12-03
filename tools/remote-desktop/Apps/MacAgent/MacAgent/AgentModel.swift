import CoreGraphics
import Foundation
import Observation

/// What the menu shows. Updated only by `AgentController`.
@MainActor @Observable
final class AgentModel {
    enum Listening: Equatable {
        case off
        case starting
        /// Listening is on but this Mac has no Tailscale address; the agent binds nothing until it has one.
        case waitingForTailscale
        case on(addresses: [String], port: UInt16)
        case failed(String)
    }

    var listening: Listening = .off
    /// The connected viewer, e.g. "Malcom's iPhone (iPhone)".
    var viewer: String?
    var lastEvent: String?
    /// The viewer's latest stats line while streaming.
    var stats: String?
    var screenRecordingGranted = CGPreflightScreenCaptureAccess()
    /// Accessibility (posting input events). Polled at 1 Hz by `AgentController` while listening.
    var accessibilityGranted = AccessibilityPermission.isGranted
    /// "Allow control" in the menu; off makes sessions view-only. Persisted in `rd.allowControl` (default on).
    var allowControl: Bool = UserDefaults.standard.object(forKey: "rd.allowControl") as? Bool ?? true {
        didSet { UserDefaults.standard.set(allowControl, forKey: "rd.allowControl") }
    }
    /// A password field has focus on the Mac (`IsSecureEventInputEnabled`).
    var secureInput = false
    /// The Mac's screen is locked.
    var screenLocked = false
    var fingerprint: String?
    /// The pairing window's content; nil while it has nothing to show yet.
    var pairing: PairingState?

    var statusLine: String {
        switch listening {
        case .off: "Not listening"
        case .starting: "Starting…"
        case .waitingForTailscale: "Waiting for Tailscale"
        case .on(let addresses, _): viewer.map { "Connected: \($0)" } ?? "Listening on \(addresses.joined(separator: ", "))"
        case .failed(let message): "Error: \(message)"
        }
    }
}
