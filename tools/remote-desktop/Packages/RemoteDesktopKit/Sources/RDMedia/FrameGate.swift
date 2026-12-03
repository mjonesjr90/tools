import Synchronization

/// Caps how many video frames are between "about to be encoded" and "handed to the network".
///
/// The capture pipeline calls `tryEnter()` before encoding a frame and skips the frame if it
/// returns false. The session calls `leave()` once that frame has been sent. Frames are therefore
/// dropped *before* encoding, never after: with an infinite GOP, dropping an encoded frame would
/// break every frame that follows it, while skipping a captured frame only costs frame rate.
public final class FrameGate: Sendable {
    public static let defaultLimit = 3

    public let limit: Int
    private let count = Mutex(0)

    public init(limit: Int = FrameGate.defaultLimit) {
        self.limit = max(limit, 1)
    }

    /// The number of frames currently inside the gate.
    public var inFlight: Int { count.withLock { $0 } }

    /// Takes a slot if one is free. Every `true` must be matched by exactly one `leave()`.
    public func tryEnter() -> Bool {
        count.withLock { count in
            guard count < limit else { return false }
            count += 1
            return true
        }
    }

    /// Gives a slot back: the frame was sent, or was abandoned after entering.
    public func leave() {
        count.withLock { count in
            if count > 0 { count -= 1 }
        }
    }
}
