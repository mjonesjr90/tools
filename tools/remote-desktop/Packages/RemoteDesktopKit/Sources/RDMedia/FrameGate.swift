import Synchronization

/// Caps how many video frames are between "about to be encoded" and "handed to the network".
///
/// The capture pipeline calls `tryEnter()` before encoding a frame and skips the frame if it
/// returns false. The session calls `leave()` once that frame has been sent. Frames are therefore
/// dropped *before* encoding, never after: with an infinite GOP, dropping an encoded frame would
/// break every frame that follows it, while skipping a captured frame only costs frame rate.
public final class FrameGate: Sendable {
    public static let defaultLimit = 3

    /// What has passed through the gate since it was made. `refused / (entered + refused)` is the
    /// share of captures the network could not take, which is what rate control watches.
    public struct Counters: Sendable, Equatable {
        /// `tryEnter()` returned true.
        public var entered: UInt64
        /// `tryEnter()` returned false: the capture was skipped because the network is behind.
        public var refused: UInt64
        /// Entered, but the encoder dropped or failed the frame, so nothing was sent.
        public var abandoned: UInt64

        public init(entered: UInt64 = 0, refused: UInt64 = 0, abandoned: UInt64 = 0) {
            self.entered = entered
            self.refused = refused
            self.abandoned = abandoned
        }
    }

    private struct State {
        var count = 0
        var counters = Counters()
    }

    public let limit: Int
    private let state = Mutex(State())

    public init(limit: Int = FrameGate.defaultLimit) {
        self.limit = max(limit, 1)
    }

    /// The number of frames currently inside the gate.
    public var inFlight: Int { state.withLock { $0.count } }

    public var counters: Counters { state.withLock { $0.counters } }

    /// Takes a slot if one is free. Every `true` must be matched by exactly one `leave`.
    public func tryEnter() -> Bool {
        state.withLock { state in
            guard state.count < limit else {
                state.counters.refused += 1
                return false
            }
            state.count += 1
            state.counters.entered += 1
            return true
        }
    }

    /// Gives a slot back: the frame was sent, or was abandoned after entering.
    /// - Parameter abandoned: The source passes true when it entered the gate and then yielded no
    ///   frame, because the encoder dropped or failed it.
    public func leave(abandoned: Bool = false) {
        state.withLock { state in
            guard state.count > 0 else { return }
            state.count -= 1
            if abandoned { state.counters.abandoned += 1 }
        }
    }
}
