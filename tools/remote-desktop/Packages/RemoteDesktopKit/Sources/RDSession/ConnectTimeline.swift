/// How long a session took to get going, in milliseconds from the start of `run()`. A field is
/// `nil` until that point has been reached. For the stats overlay and the agent's log, so every
/// part of connecting has a number (docs/M4-DESIGN.md §8).
public struct ConnectTimeline: Sendable, Equatable {
    /// Client: the transport connected (QUIC and TLS are done). Agent: always 0, the session
    /// starts with an accepted connection.
    public var connectedMs: Double?
    /// The hello was accepted: the client has the ack, the agent has sent it.
    public var establishedMs: Double?
    /// The first `videoConfig` was received (client) or sent (agent).
    public var configuredMs: Double?
    /// Client: the first frame was handed to `frames`. Agent: the first frame's send returned.
    public var firstFrameMs: Double?

    public init(
        connectedMs: Double? = nil, establishedMs: Double? = nil, configuredMs: Double? = nil, firstFrameMs: Double? = nil
    ) {
        self.connectedMs = connectedMs
        self.establishedMs = establishedMs
        self.configuredMs = configuredMs
        self.firstFrameMs = firstFrameMs
    }
}

extension Duration {
    var milliseconds: Double {
        Double(components.seconds) * 1000 + Double(components.attoseconds) / 1e15
    }
}
