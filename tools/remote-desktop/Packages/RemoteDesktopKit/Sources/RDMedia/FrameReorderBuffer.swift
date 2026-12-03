/// Puts received video frames back in order and decides when to give up waiting.
///
/// Every frame travels on its own stream, so frame N+1 can finish arriving before frame N,
/// especially when N is a large keyframe. A decoder needs them in order. This buffer holds early
/// frames until their predecessors arrive. The transport is reliable, so a missing frame is only
/// ever *late*; when it is too late, the buffer asks for a keyframe and skips ahead to it.
///
/// It is a pure value: the caller passes in the current time, which makes it deterministic to test.
public struct FrameReorderBuffer: Sendable {
    public struct Configuration: Sendable, Equatable {
        /// Give up on a missing frame once this many later frames are waiting behind it.
        public var maxHeld: Int
        /// Give up on a missing frame once the oldest frame behind it has waited this long.
        public var maxWait: Duration
        /// While waiting for a keyframe, ask again this often.
        public var keyframeRequestInterval: Duration

        public init(
            maxHeld: Int = 30, maxWait: Duration = .milliseconds(500),
            keyframeRequestInterval: Duration = .milliseconds(1000)
        ) {
            self.maxHeld = max(maxHeld, 1)
            self.maxWait = maxWait
            self.keyframeRequestInterval = keyframeRequestInterval
        }
    }

    public enum Output: Sendable, Equatable {
        /// Hand this frame to the decoder. Frames come out in `frameID` order, and the first one
        /// after a gap is always a keyframe.
        case deliver(EncodedFrame)
        /// Ask the agent for a keyframe.
        case requestKeyframe
    }

    public let configuration: Configuration
    /// Frames discarded: late arrivals, and frames skipped over on the way to a keyframe.
    public private(set) var droppedCount: UInt64 = 0
    /// True while frames are being withheld until a keyframe arrives.
    public private(set) var isAwaitingKeyframe = false

    private var expected: UInt32 = 0
    private var held: [UInt32: (frame: EncodedFrame, arrived: ContinuousClock.Instant)] = [:]
    private var lastRequest: ContinuousClock.Instant?

    public init(configuration: Configuration = Configuration()) {
        self.configuration = configuration
    }

    /// For tests: start as if `firstFrameID` were the next frame due.
    init(configuration: Configuration = Configuration(), firstFrameID: UInt32) {
        self.configuration = configuration
        expected = firstFrameID
    }

    /// The number of early frames currently waiting.
    public var heldCount: Int { held.count }

    /// Adds a frame that has fully arrived.
    public mutating func insert(_ frame: EncodedFrame, now: ContinuousClock.Instant) -> [Output] {
        let distance = Self.distance(from: expected, to: frame.frameID)
        guard distance >= 0 else {
            // Late: its successor was already delivered or skipped.
            droppedCount += 1
            return []
        }

        if frame.isKeyframe, distance > 0 || isAwaitingKeyframe {
            // A keyframe decodes on its own, so jump straight to it.
            return resynchronise(on: frame)
        }

        if isAwaitingKeyframe {
            // Keep it: the keyframe we asked for may still be in flight and this frame may follow it.
            hold(frame, now: now)
            return requestIfDue(now: now)
        }

        if distance == 0 {
            expected &+= 1
            return [.deliver(frame)] + drain()
        }

        hold(frame, now: now)
        return held.count > configuration.maxHeld ? declareGap(now: now) : []
    }

    /// Call regularly (a few times per `maxWait`) so that waiting can time out.
    public mutating func tick(now: ContinuousClock.Instant) -> [Output] {
        if isAwaitingKeyframe {
            return requestIfDue(now: now)
        }
        guard let oldest = held.values.map(\.arrived).min(), now - oldest >= configuration.maxWait else {
            return []
        }
        return declareGap(now: now)
    }

    /// The decoder lost sync for a reason this buffer can't see (a decode error, or the app
    /// returning to the foreground). Withholds frames until the next keyframe.
    /// - Returns: `[.requestKeyframe]` unless one was requested very recently.
    public mutating func awaitKeyframe(now: ContinuousClock.Instant) -> [Output] {
        isAwaitingKeyframe = true
        return requestIfDue(now: now)
    }

    // MARK: Internals

    private mutating func resynchronise(on keyframe: EncodedFrame) -> [Output] {
        isAwaitingKeyframe = false
        lastRequest = nil
        expected = keyframe.frameID &+ 1
        // Anything older than the keyframe is now useless.
        for id in held.keys where Self.distance(from: expected, to: id) < 0 {
            held[id] = nil
            droppedCount += 1
        }
        return [.deliver(keyframe)] + drain()
    }

    private mutating func drain() -> [Output] {
        var outputs: [Output] = []
        while let next = held.removeValue(forKey: expected) {
            outputs.append(.deliver(next.frame))
            expected &+= 1
        }
        return outputs
    }

    private mutating func hold(_ frame: EncodedFrame, now: ContinuousClock.Instant) {
        if held.updateValue((frame, now), forKey: frame.frameID) != nil {
            droppedCount += 1  // a duplicate
        }
        // While waiting for a keyframe the set is bounded by discarding the oldest.
        while isAwaitingKeyframe, held.count > configuration.maxHeld,
            let oldest = held.keys.min(by: { Self.distance(from: $0, to: $1) > 0 })
        {
            held[oldest] = nil
            droppedCount += 1
        }
    }

    private mutating func declareGap(now: ContinuousClock.Instant) -> [Output] {
        isAwaitingKeyframe = true
        return requestIfDue(now: now)
    }

    private mutating func requestIfDue(now: ContinuousClock.Instant) -> [Output] {
        if let lastRequest, now - lastRequest < configuration.keyframeRequestInterval {
            return []
        }
        lastRequest = now
        return [.requestKeyframe]
    }

    /// Signed distance between frame IDs using serial-number arithmetic, so it stays correct when
    /// the 32-bit counter wraps.
    static func distance(from: UInt32, to: UInt32) -> Int32 {
        Int32(bitPattern: to &- from)
    }
}
