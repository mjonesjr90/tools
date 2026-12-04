import RDProtocol

/// Decides whether the viewer connects again by itself after a session ended, and how soon
/// (docs/M4-DESIGN.md §8). Pure: the app tells it why each attempt ended and how long it has
/// been trying.
///
/// - **Never** after the user stopped, after a goodbye from the Mac (it quit, disconnected this
///   viewer, or this device's newer connection replaced this one), or when asking again cannot
///   help: not paired, another Mac answered, the wrong protocol version, unauthorized, a protocol error.
/// - **Busy** (another device is viewing): every `busyDelay`.
/// - **Everything else** (connection lost, timed out, could not connect): walks `delays`,
///   repeating the last one.
/// - Gives up once `window` has passed since the connection was lost.
public struct ReconnectPolicy: Sendable, Equatable {
    public enum Decision: Sendable, Equatable {
        case retry(after: Duration)
        case giveUp
    }

    public var delays: [Duration]
    public var window: Duration
    public var busyDelay: Duration = .seconds(4)
    /// How many attempts have failed since the last success.
    public private(set) var attempts = 0

    public init(
        delays: [Duration] = [.zero, .milliseconds(300), .seconds(1), .seconds(2), .seconds(4)],
        window: Duration = .seconds(90)
    ) {
        self.delays = delays
        self.window = window
    }

    /// - Parameters:
    ///   - reason: Why the session (or the last attempt to reconnect) ended.
    ///   - elapsed: Since the session that was working ended; `.zero` for that first loss.
    public mutating func next(after reason: SessionEndReason, elapsed: Duration) -> Decision {
        let delay: Duration
        switch reason {
        case .stopped, .notPaired, .agentIdentityMismatch, .peerSaidBye:
            return .giveUp
        case .rejected(let reject):
            switch reject.code {
            case .busy: delay = busyDelay
            case .timeout: delay = nextDelay()
            default: return .giveUp
            }
        case .timedOut, .connectFailed, .connectionLost:
            delay = nextDelay()
        }
        // The attempt must start inside the window.
        guard elapsed + delay < window else { return .giveUp }
        attempts += 1
        return .retry(after: delay)
    }

    /// A session is streaming again: the next loss starts from the first delay.
    public mutating func succeeded() {
        attempts = 0
    }

    private func nextDelay() -> Duration {
        guard !delays.isEmpty else { return .seconds(1) }
        return delays[min(attempts, delays.count - 1)]
    }
}
