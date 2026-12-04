import RDProtocol

/// Decides what is an echo (docs/M7-DESIGN.md §5.2). A value with no clock and no I/O.
///
/// It remembers one thing about the two clipboards: the digest both sides last agreed on
/// (`synced`: what we last wrote from the peer, or what the peer last confirmed taking from us)
/// and the local change count that goes with it. Three rules follow:
/// 1. a change count we have already looked at (our own write's included) is not worth reading;
/// 2. content whose digest is `synced` is not sent: the peer has it;
/// 3. a transfer whose digest is `synced` is not written while the local count is still the synced one.
public struct ClipboardEchoFilter: Sendable, Equatable {
    /// The last local change count dealt with: read, written by us, or taken as the baseline.
    public private(set) var seenChangeCount: Int
    public private(set) var synced: ClipboardDigest?
    public private(set) var syncedChangeCount: Int?

    /// - Parameter baselineChangeCount: The count found at connect. What is on the clipboard then is not sent.
    public init(baselineChangeCount: Int) {
        seenChangeCount = baselineChangeCount
    }

    /// The local count is `count`: is the clipboard worth reading?
    public func shouldRead(changeCount count: Int) -> Bool {
        count != seenChangeCount
    }

    /// The clipboard at `count` was looked at and nothing is to be sent (empty, private, refused).
    public mutating func noteSeen(changeCount count: Int) {
        seenChangeCount = count
    }

    /// The clipboard at `count` was read and has `digest`: send it?
    public mutating func shouldSend(_ digest: ClipboardDigest, changeCount count: Int) -> Bool {
        seenChangeCount = count
        guard digest == synced else { return true }
        // The same content again (re-copied, or rewritten by a clipboard manager): still in step.
        syncedChangeCount = count
        return false
    }

    /// A transfer with `digest` arrived while the local count is `count`: write it?
    public func shouldWrite(_ digest: ClipboardDigest, changeCount count: Int) -> Bool {
        !(digest == synced && count == syncedChangeCount)
    }

    /// We wrote the peer's `digest`; the write left the local count at `count`.
    public mutating func didWrite(_ digest: ClipboardDigest, changeCount count: Int) {
        synced = digest
        syncedChangeCount = count
        seenChangeCount = count
    }

    /// The peer confirmed holding `digest`, which we read at local count `count`.
    public mutating func didSend(_ digest: ClipboardDigest, changeCount count: Int) {
        synced = digest
        syncedChangeCount = count
    }
}
