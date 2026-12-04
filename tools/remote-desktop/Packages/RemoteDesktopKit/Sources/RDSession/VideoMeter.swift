/// Counts what the agent sends: bytes, frames and how long each frame waited between leaving the
/// encoder and its send returning. Pure, with the time passed in.
///
/// Two views of the same sends: the **interval** since `takeInterval()` was last called (what the
/// rate controller samples), and the **last second** (what `AgentStats` reports).
struct VideoMeter {
    typealias Instant = ContinuousClock.Instant

    struct Interval: Equatable {
        var bytes = 0
        var frames = 0
        /// Worst encoder-output → send-returned delay, including a send that has not returned yet.
        var worstDelayMs = 0.0
    }

    struct LastSecond: Equatable {
        var bitrate = 0
        var fps = 0.0
        var worstDelayMs = 0.0
    }

    private struct Sent {
        var at: Instant
        var bytes: Int
        var delayMs: Double
    }

    private var interval = Interval()
    private var recent: [Sent] = []
    /// When the frame now being sent left the encoder.
    private var inFlightSince: Instant?
    private(set) var totalFrames: UInt64 = 0

    /// A frame is about to be sent. `readyAt`: when it left the encoder.
    mutating func sending(readyAt: Instant) {
        inFlightSince = readyAt
    }

    /// The send returned (or failed, with `bytes` 0).
    mutating func sent(bytes: Int, readyAt: Instant, now: Instant) {
        inFlightSince = nil
        let delayMs = max((now - readyAt).milliseconds, 0)
        interval.worstDelayMs = max(interval.worstDelayMs, delayMs)
        guard bytes > 0 else { return }
        interval.bytes += bytes
        interval.frames += 1
        totalFrames += 1
        recent.append(Sent(at: now, bytes: bytes, delayMs: delayMs))
    }

    /// What happened since the last call, and starts a new interval.
    mutating func takeInterval(now: Instant) -> Interval {
        var result = interval
        result.worstDelayMs = max(result.worstDelayMs, stuckMs(now: now))
        interval = Interval()
        return result
    }

    mutating func lastSecond(now: Instant) -> LastSecond {
        recent.removeAll { now - $0.at > .seconds(1) }
        return LastSecond(
            bitrate: recent.reduce(0) { $0 + $1.bytes } * 8, fps: Double(recent.count),
            worstDelayMs: max(recent.map(\.delayMs).max() ?? 0, stuckMs(now: now)))
    }

    /// A send that is still out counts for as long as it has been waiting.
    private func stuckMs(now: Instant) -> Double {
        inFlightSince.map { max((now - $0).milliseconds, 0) } ?? 0
    }
}
