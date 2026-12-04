import Foundation
import RDProtocol

/// A device's general pasteboard, as the sessions see it (docs/M7-DESIGN.md §4.2). The Mac agent
/// and the iOS app each implement it; `RecordingClipboard` is the one for tests.
public protocol LocalClipboard: Sendable {
    /// Cheap, and never touches contents. Changes on every write, ours included.
    func changeCount() async -> Int
    /// The clipboard as it is now, with nothing over `limits`. The agent's session calls this only
    /// after the count has moved, or when the viewer asked.
    func read(limits: ClipboardLimits) async -> ClipboardRead
    /// Replaces the clipboard. Returns the change count once the write is complete, or `nil` if it failed.
    func write(_ content: ClipboardContent) async -> Int?
    /// Whether reads and writes can work at all right now. Asked every poll interval: must be cheap.
    func status() async -> ClipboardStatus
}

public enum ClipboardRead: Sendable, Equatable {
    /// `dropped`: representations left out because they were over the limits.
    case content(ClipboardContent, dropped: [ClipboardType])
    /// Nothing of a type we carry.
    case empty
    /// Deliberately not read.
    case skipped(Skip)
    /// The system refused the read.
    case denied

    public enum Skip: Sendable, Equatable {
        /// Marked concealed (a password manager's copy).
        case concealed
        /// Marked transient or auto-generated.
        case transient
        /// A file copy; files travel in M9.
        case files
        /// A placeholder for another device's clipboard (Universal Clipboard).
        case remote
        /// Everything there is over the limits.
        case tooLarge
    }
}

/// What the app shows about clipboard traffic. Never contents.
public enum ClipboardEvent: Sendable, Equatable {
    /// The peer's clipboard was written to this device's.
    case received(ClipboardSummary)
    /// This device's clipboard went to the peer, and what the peer made of it. `.failed` also
    /// stands for no answer in time, `.superseded` for a newer copy overtaking this one.
    case sent(ClipboardSummary, ClipboardAck.Result)
    /// A local copy that was held back.
    case notSent(ClipboardRead.Skip)
    /// Client only: a request brought no transfer (`.empty`, `.refused`, `.failed`).
    case requestFailed(ClipboardAck.Result)
    /// Client only: the agent's `clipboardStatus`.
    case status(ClipboardStatus)
}
