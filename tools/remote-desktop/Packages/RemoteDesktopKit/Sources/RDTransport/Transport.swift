import RDProtocol

/// Where to reach the Mac agent: a MagicDNS name or a Tailscale `100.x.y.z` address, plus a port.
public struct Endpoint: Sendable, Hashable {
    public var host: String
    public var port: UInt16

    public static let defaultPort: UInt16 = 7300

    public init(host: String, port: UInt16 = Endpoint.defaultPort) {
        self.host = host
        self.port = port
    }
}

/// A connection to a peer. The apps only see this protocol, so the QUIC implementation
/// (M1) or an embedded-Tailscale one can be swapped in without touching them.
public protocol Transport: Sendable {
    func connect(to endpoint: Endpoint) async throws
    func send(_ frame: Frame) async throws
    /// Frames received on the reliable control/input channel.
    func frames() -> AsyncThrowingStream<Frame, any Error>
    func close() async
}
