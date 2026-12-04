import Foundation
import Observation
import OSLog
import RDInput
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
    /// This device has a clipboard the Mac has not had from us: the count moved since the last one sent or
    /// received, and there is text or an image. Known without reading anything (§2.1), so it never prompts.
    private(set) var hasNewLocal = false
    /// A send or a request is on its way.
    private(set) var isBusy = false

    /// Presses keys on the Mac (the session model's input path): Paste ends with ⌘V there.
    @ObservationIgnored var sendInput: (InputEvent) -> Void = { _ in }
    /// Whether the Mac can be controlled now (view-only otherwise): no ⌘V without it.
    @ObservationIgnored var canControl: () -> Bool = { false }

    /// This device's pasteboard, as the session writes it.
    @ObservationIgnored let pasteboard = PhonePasteboard()
    @ObservationIgnored private weak var session: ClientSession?
    /// What may travel now, either way (Q4).
    @ObservationIgnored private(set) var limits = ClipboardLimits()
    @ObservationIgnored private let log = Logger(subsystem: "com.malcomjones.remotedesktop", category: "clipboard")
    /// The pasteboard's change count when it was last sent, received, or taken as the baseline at connect.
    @ObservationIgnored private var lastHandledCount: Int?
    /// What the last send left out for its size, added to the next "Sent" line.
    @ObservationIgnored private var droppedNote: String?
    @ObservationIgnored private var changeTask: Task<Void, Never>?
    /// The current session's handshake found that both sides share clipboards.
    @ObservationIgnored private var isNegotiated = false
    /// The app came back with a new clipboard before the session was established: send it once it is.
    @ObservationIgnored private var pendingAutoSend = false
    /// The count of the last automatic read, so a refused read isn't asked again for the same copy.
    @ObservationIgnored private var lastAutoSendCount: Int?
    #if DEBUG
    /// The demo session: the panel works, sends are counted, nothing leaves the device.
    @ObservationIgnored private var isDemo = false
    @ObservationIgnored private(set) var demoSends = 0
    #endif

    init() {
        // Copies made in this app while it is in front; other apps' copies are seen on return (`refresh`).
        changeTask = Task { [weak self] in
            for await _ in NotificationCenter.default.notifications(named: UIPasteboard.changedNotification) {
                self?.refresh()
            }
        }
    }

    /// Connecting to a Mac: what is on the clipboard now is not new (Q2: nothing travels at connect).
    func baseline() {
        lastHandledCount = UIPasteboard.general.changeCount
        refresh()
    }

    /// Updates the dot. Cheap: a count and two flags.
    func refresh() {
        let count = UIPasteboard.general.changeCount
        let isNew = count != lastHandledCount && PhonePasteboard.hasContent
        if hasNewLocal != isNew { hasNewLocal = isNew }
    }

    /// The policy for a session starting on `network`, from the settings.
    func policy(for network: NetworkKind.Status) -> ClipboardPolicy {
        limits = SessionSettings.clipboardLimits(for: network)
        return ClipboardPolicy(push: SessionSettings.clipboardFromMac, limits: limits)
    }

    /// A new session (first connect or reconnect) carries this device's pasteboard.
    func attach(_ session: ClientSession) {
        self.session = session
        isNegotiated = false
    }

    /// The handshake is done: whether the agent shares clipboards.
    func established(_ session: ClientSession, negotiated: Bool) {
        guard session === self.session else { return }
        if isAvailable != negotiated { isAvailable = negotiated }
        if !negotiated, agentStatus != nil { agentStatus = nil }
        isNegotiated = negotiated
        if negotiated, pendingAutoSend { autoSend() }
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
        isNegotiated = false
        pendingAutoSend = false
        lastAutoSendCount = nil
        #if DEBUG
        isDemo = false
        #endif
        droppedNote = nil
        isBusy = false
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
            if let written = pasteboard.lastWrittenChangeCount { lastHandledCount = written }
            refresh()
        case .sent(let summary, let result):
            log.notice("clipboard sent \(summary.description, privacy: .public) \(result.rawValue, privacy: .public)")
            switch result {
            case .applied, .unchanged:
                note = Note(text: "Sent: \(summary)" + (droppedNote.map { "; \($0)" } ?? ""), systemImage: "arrow.up.doc")
                droppedNote = nil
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

    // MARK: Sending and asking

    /// The Paste button's tap: what the system handed over goes to the Mac, even if it holds it already.
    func sendPasted(_ providers: [NSItemProvider]) {
        let count = UIPasteboard.general.changeCount
        let load = PhonePasteboard.loadTask(providers: providers)
        isBusy = true
        Task {
            let delivered = await send(load.value, changeCount: count, force: true)
            isBusy = false
            // Paste means paste: once the Mac holds it, ⌘V puts it at the Mac's cursor.
            if delivered, SessionSettings.clipboardPasteOnMac, canControl() {
                KeyChord.paste.events.forEach(sendInput)
                note = Note(text: "Pasted on the Mac" + (note.map { " (\($0.text.replacingOccurrences(of: "Sent: ", with: "")))" } ?? ""),
                            systemImage: "doc.on.clipboard")
            }
        }
    }

    /// Fits what was read to the limits and sends it; the status line says how it went.
    /// - Returns: whether the Mac now holds it (applied, or already had it).
    @discardableResult
    private func send(_ loaded: PhonePasteboard.Loaded, changeCount: Int, force: Bool) async -> Bool {
        let full: ClipboardContent
        switch loaded {
        case .empty:
            note = Note(text: "Nothing to send: the clipboard has no text or image", systemImage: "clipboard")
            return false
        case .denied:
            note = Note(text: "iOS didn't allow reading the clipboard. Paste still sends it.", systemImage: "hand.raised")
            return false
        case .content(let content):
            full = content
        }
        let fitted = limits.fit(full)
        let tooLarge = fitted.dropped.map { type in
            let bytes = full.representations.first { $0.type == type }?.data.count ?? 0
            let name = type.isImage ? "Image" : type == .rtf ? "Formatting" : "Text"
            return "\(name) too large (\(bytes.formatted(.byteCount(style: .file))))"
        }
        guard let content = fitted.content else {
            note = Note(text: tooLarge.joined(separator: ", "), systemImage: "exclamationmark.triangle")
            return false
        }
        droppedNote = tooLarge.isEmpty ? nil : tooLarge.joined(separator: ", ").lowercased()
        #if DEBUG
        if isDemo {
            demoSends += 1
            log.notice("demo clipboard \(content.summary.description, privacy: .public), not sent")
            note = Note(text: "Demo: counted, not sent (\(content.summary))", systemImage: "arrow.up.doc")
            droppedNote = nil
            lastHandledCount = changeCount
            refresh()
            return false
        }
        #endif
        guard let session else { return false }
        let result = await session.sendClipboard(content, changeCount: changeCount, limits: limits, force: force)
        if result == .applied || result == .unchanged {
            lastHandledCount = changeCount
            refresh()
            return true
        }
        return false
    }

    // MARK: Automatic send (step 7)

    /// The app is in front again. With *Send Automatically* on and a new clipboard, it goes to the Mac now, or
    /// once the session is established if it is still connecting. This reads the pasteboard programmatically:
    /// iOS asks *Allow Paste?* unless the owner chose *Allow* for the app (§2.1).
    func becameActive() {
        refresh()
        guard SessionSettings.clipboardAutoSend, hasNewLocal,
            UIPasteboard.general.changeCount != lastAutoSendCount
        else { return }
        if isNegotiated { autoSend() } else if session != nil { pendingAutoSend = true }
    }

    private func autoSend() {
        pendingAutoSend = false
        let count = UIPasteboard.general.changeCount
        guard SessionSettings.clipboardAutoSend, count != lastHandledCount, PhonePasteboard.hasContent else { return }
        lastAutoSendCount = count
        let load = PhonePasteboard.loadTask(providers: UIPasteboard.general.itemProviders)
        isBusy = true
        Task {
            await send(load.value, changeCount: count, force: false)
            isBusy = false
        }
    }

    /// *Get Mac Clipboard*: the Mac's clipboard as it is now arrives like any copy.
    func requestMacClipboard() {
        #if DEBUG
        if isDemo {
            note = Note(text: "Demo: there is no Mac clipboard", systemImage: "clipboard")
            return
        }
        #endif
        guard let session else { return }
        let limits = limits
        note = Note(text: "Asking the Mac…", systemImage: "arrow.down.doc")
        Task { await session.requestClipboard(limits: limits) }
    }

    #if DEBUG
    /// The demo session (`-rd.demoSession YES`): the panel shows and its sends are counted.
    func startDemo() {
        reset()
        isDemo = true
        isNegotiated = true
        isAvailable = true
        agentStatus = ClipboardStatus()
        demoSends = 0
        baseline()
    }
    #endif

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
