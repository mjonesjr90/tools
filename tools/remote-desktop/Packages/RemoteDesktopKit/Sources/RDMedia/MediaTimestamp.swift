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
