import CoreGraphics
import Foundation
import Observation
import RDSecurity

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
    /// The connected device's paired name.
    var viewer: String?
    var connectedSince: Date?
    /// Devices allowed to connect, oldest pairing first.
    var pairedDevices: [PairedDevice] = []
    /// The agent's key fell back to software (no Secure Enclave / data-protection Keychain).
    var keyInSoftware = false
    /// The last connection's `tailscale whois` check could not run.
    var identityCheckUnavailable = false
    /// Owner decision M3 Q2: refuse connections when `tailscale whois` can't run. Persisted by the controller.
    var requireIdentityCheck = UserDefaults.standard.bool(forKey: "rd.requireTailscaleIdentity")
    var lastEvent: String?
    /// The viewer's latest stats line while streaming. Not observed: it changes every second, and every observed
    /// change rebuilds the open menu so its items jump under the pointer. The menu reads it when it opens.
    @ObservationIgnored var stats: String?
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
    /// *Share Clipboard* (M7). The controller persists it.
    var shareClipboard = ClipboardSettings.share
    /// *Include Private Items*: concealed, transient and auto-generated items are sent too (owner decision Q3).
    var clipboardIncludesPrivate = ClipboardSettings.includesPrivateItems {
        didSet { UserDefaults.standard.set(clipboardIncludesPrivate, forKey: ClipboardSettings.privateKey) }
    }
    /// The last clipboard transfer, as the menu shows it: types, sizes, direction, time.
    var clipboardLast: String?
    /// Set while macOS refuses or asks before pasteboard reads.
    var clipboardBlocked: String?

    var clipboardLine: String? {
        guard shareClipboard else { return viewer != nil ? "Clipboard: sharing off" : nil }
        return clipboardBlocked ?? clipboardLast
    }
    /// The pairing window's content; nil while it has nothing to show yet.
    var pairing: PairingState?

    var statusLine: String {
        switch listening {
        case .off: "Not listening"
        case .starting: "Starting…"
        case .waitingForTailscale: "Waiting for Tailscale"
        case .on(let addresses, _):
            if let viewer {
                connectedSince.map { "Connected: \(viewer) since \($0.formatted(date: .omitted, time: .shortened))" }
                    ?? "Connected: \(viewer)"
            } else {
                "Listening on \(addresses.joined(separator: ", "))"
            }
        case .failed(let message): "Error: \(message)"
        }
    }
}
