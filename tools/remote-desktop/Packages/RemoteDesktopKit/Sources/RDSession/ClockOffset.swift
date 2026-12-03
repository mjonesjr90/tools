import RDProtocol

/// What one ping/pong exchange measured.
public struct RoundTrip: Sendable, Equatable {
    /// The latest round-trip time, in milliseconds.
    public var rttMs: Double
    /// An exponentially smoothed round-trip time, in milliseconds.
    public var smoothedRttMs: Double
    /// Peer clock minus local clock, in microseconds, taken from the recent exchange with the
    /// shortest round trip (the one least distorted by queueing).
    public var clockOffsetMicroseconds: Int64

    public init(rttMs: Double, smoothedRttMs: Double, clockOffsetMicroseconds: Int64) {
        self.rttMs = rttMs
        self.smoothedRttMs = smoothedRttMs
        self.clockOffsetMicroseconds = clockOffsetMicroseconds
    }
}

/// Turns pongs into round-trip time and an estimate of the offset between the two clocks.
///
/// The offset assumes the path is symmetric: the peer's clock read `receivedAt` halfway through
/// the round trip. It lets the client express the agent's capture timestamps in its own clock.
public struct ClockOffsetEstimator: Sendable {
    private struct Sample {
        var rtt: UInt64
        var offset: Int64
    }

    private var window: [Sample] = []
    private var smoothed: Double?
    private var sampleCount = 0
    /// The smoothed value starts as the smallest of this many samples.
    static let seedSamples = 3
    private let windowSize: Int

    public init(windowSize: Int = 8) {
        self.windowSize = max(windowSize, 1)
    }

    public private(set) var latest: RoundTrip?

    /// - Parameter now: Local clock, microseconds, when the pong arrived.
    /// - Returns: `nil` for a pong that can't be ours (it claims to have been sent in the future).
    @discardableResult
    public mutating func record(_ pong: Pong, now: UInt64) -> RoundTrip? {
        guard now >= pong.sentAt else { return nil }
        let rtt = now - pong.sentAt
        let midpoint = pong.sentAt + rtt / 2
        let offset = Int64(clamping: pong.receivedAt) - Int64(clamping: midpoint)

        window.append(Sample(rtt: rtt, offset: offset))
        if window.count > windowSize { window.removeFirst(window.count - windowSize) }

        let rttMs = Double(rtt) / 1000
        // The first exchanges of a session compete with the handshake and video start-up and can
        // be far too long. Seeding the average with one of those would take seconds to wear off,
        // so the first few samples only ever lower it.
        sampleCount += 1
        let smoothedMs: Double =
            if let smoothed {
                sampleCount <= Self.seedSamples ? min(smoothed, rttMs) : smoothed * 0.8 + rttMs * 0.2
            } else {
                rttMs
            }
        smoothed = smoothedMs
        // The window is never empty here.
        let best = window.min { $0.rtt < $1.rtt }!
        let result = RoundTrip(rttMs: rttMs, smoothedRttMs: smoothedMs, clockOffsetMicroseconds: best.offset)
        latest = result
        return result
    }
}
