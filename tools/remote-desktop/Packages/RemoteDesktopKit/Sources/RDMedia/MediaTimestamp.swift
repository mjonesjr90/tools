/// A capture timestamp in microseconds on the agent's clock. Every video frame and audio
/// packet carries one so the client can report glass-to-glass latency.
public struct MediaTimestamp: Sendable, Hashable, Comparable {
    public var microseconds: UInt64

    public init(microseconds: UInt64) {
        self.microseconds = microseconds
    }

    public init(seconds: Double) {
        self.microseconds = UInt64((seconds * 1_000_000).rounded())
    }

    public var seconds: Double { Double(microseconds) / 1_000_000 }

    public static func < (lhs: Self, rhs: Self) -> Bool { lhs.microseconds < rhs.microseconds }
}

/// Tailscale's MTU. Datagrams (audio, and video if we go that way) must fit under it.
public let tailscaleMTU = 1280

#if canImport(Darwin)
import Darwin

extension MediaTimestamp {
    /// The current time on the host clock: the same clock ScreenCaptureKit stamps frames with
    /// (`mach_absolute_time`, which does not advance while the machine sleeps).
    public static var hostNow: MediaTimestamp {
        MediaTimestamp(microseconds: clock_gettime_nsec_np(CLOCK_UPTIME_RAW) / 1000)
    }
}
#endif
