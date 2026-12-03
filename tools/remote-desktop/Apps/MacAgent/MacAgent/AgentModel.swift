import CoreGraphics
import Foundation
import Observation

/// What the menu shows. Updated only by `AgentController`.
@MainActor @Observable
final class AgentModel {
    enum Listening: Equatable {
        case off
        case starting
        case on(port: UInt16)
        case failed(String)
    }

    var listening: Listening = .off
    /// The connected viewer, e.g. "Malcom's iPhone (iPhone)".
    var viewer: String?
    var lastEvent: String?
    /// The viewer's latest stats line while streaming.
    var stats: String?
    var screenRecordingGranted = CGPreflightScreenCaptureAccess()
    var fingerprint: String?
    /// Tailscale (100.64.0.0/10) addresses of this Mac, for typing into the phone.
    var tailscaleAddresses: [String] = TailscaleAddresses.current()

    var statusLine: String {
        switch listening {
        case .off: "Not listening"
        case .starting: "Starting…"
        case .on(let port): viewer.map { "Connected: \($0)" } ?? "Listening on port \(port)"
        case .failed(let message): "Error: \(message)"
        }
    }
}
