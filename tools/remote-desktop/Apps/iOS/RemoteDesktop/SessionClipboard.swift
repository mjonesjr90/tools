import Foundation
import Observation
import OSLog
import RDProtocol
import RDSession
import UIKit

/// The session's clipboard sharing (M7-DESIGN §4.4), for the session model and the clipboard panel: the policy
/// sent to the Mac, what the Mac says, and one status line. Types and sizes only, never contents.
///
/// Its observed properties change at human pace and are read only inside the clipboard control's own views, so a
/// clipboard event does not rebuild the session view's toolbar.
@MainActor @Observable
final class SessionClipboard {
    /// One line for the panel: what last happened.
    struct Note: Equatable {
        var text: String
        var systemImage: String
        var date = Date()
    }

    /// Clipboards are shared in this session: the agent lists `"clipboard"`. Kept through a reconnect until the
    /// new session says, so the control doesn't blink.
    private(set) var isAvailable = false
    /// The Mac's side (`clipboardStatus`): `nil` before it says.
    private(set) var agentStatus: ClipboardStatus?
    private(set) var note: Note?

    /// This device's pasteboard, as the session writes it.
    @ObservationIgnored let pasteboard = PhonePasteboard()
    @ObservationIgnored private weak var session: ClientSession?
    /// What may travel now, either way (Q4).
    @ObservationIgnored private(set) var limits = ClipboardLimits()
    @ObservationIgnored private let log = Logger(subsystem: "com.malcomjones.remotedesktop", category: "clipboard")

    /// The policy for a session starting on `network`, from the settings.
    func policy(for network: NetworkKind.Status) -> ClipboardPolicy {
        limits = SessionSettings.clipboardLimits(for: network)
        return ClipboardPolicy(push: SessionSettings.clipboardFromMac, limits: limits)
    }

    /// A new session (first connect or reconnect) carries this device's pasteboard.
    func attach(_ session: ClientSession) {
        self.session = session
    }

    /// The handshake is done: whether the agent shares clipboards.
    func established(_ session: ClientSession, negotiated: Bool) {
        guard session === self.session else { return }
        if isAvailable != negotiated { isAvailable = negotiated }
        if !negotiated, agentStatus != nil { agentStatus = nil }
    }

    /// The network changed: the caps follow it (Q4).
    func networkChanged(_ network: NetworkKind.Status) {
        let policy = policy(for: network)
        guard let session else { return }
        Task { await session.setClipboardPolicy(policy) }
    }

    /// The session is over for good (Disconnect, or a new host).
    func reset() {
        session = nil
        if isAvailable { isAvailable = false }
        if agentStatus != nil { agentStatus = nil }
        note = nil
    }

    func handle(_ event: ClipboardEvent) {
        switch event {
        case .status(let status):
            agentStatus = status
        case .received(let summary):
            log.notice("clipboard received \(summary.description, privacy: .public)")
            note = Note(text: "From the Mac: \(summary)", systemImage: "arrow.down.doc")
        case .sent(let summary, let result):
            log.notice("clipboard sent \(summary.description, privacy: .public) \(result.rawValue, privacy: .public)")
            switch result {
            case .applied, .unchanged: note = Note(text: "Sent: \(summary)", systemImage: "arrow.up.doc")
            case .superseded: break
            case .tooLarge: note = Note(text: "Too large for the Mac (\(summary))", systemImage: "exclamationmark.triangle")
            case .refused: note = Note(text: "The Mac isn't taking clipboards", systemImage: "hand.raised")
            case .unsupported: note = Note(text: "The Mac can't use this kind of clipboard", systemImage: "exclamationmark.triangle")
            default: note = Note(text: "Not sent: the Mac didn't answer", systemImage: "exclamationmark.triangle")
            }
        case .notSent(let skip):
            note = Note(text: skip == .tooLarge ? "Too large to send" : "Not sent", systemImage: "exclamationmark.triangle")
        case .requestFailed(let result):
            switch result {
            case .empty: note = Note(text: "The Mac's clipboard is empty", systemImage: "clipboard")
            case .refused: note = Note(text: "Mac clipboard is private, not sent", systemImage: "lock")
            default: note = Note(text: "Couldn't get the Mac's clipboard", systemImage: "exclamationmark.triangle")
            }
        }
    }

    /// Why the Mac can't share its clipboard right now, or `nil` if it can.
    var agentProblem: String? {
        guard let status = agentStatus, !status.canRead || !status.canWrite || status.reason != nil else { return nil }
        switch status.reason {
        case ClipboardStatus.reasonOff: return "Clipboard sharing is off on the Mac"
        case ClipboardStatus.reasonDenied: return "macOS is blocking access to the Mac's clipboard"
        case ClipboardStatus.reasonAsk: return "macOS asks on the Mac before sharing its clipboard"
        default: return status.canRead ? nil : "The Mac can't read its clipboard"
        }
    }
}
