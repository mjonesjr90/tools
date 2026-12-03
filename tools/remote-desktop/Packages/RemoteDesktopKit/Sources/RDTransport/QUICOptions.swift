/// Tunables for `QUICTransport`. The defaults are chosen for a remote-desktop session over Tailscale.
public struct QUICOptions: Sendable, Equatable {
    /// The ALPN token. It names the protocol family; `Hello` negotiates the version within it.
    public static let defaultALPN = "rdkit/1"

    public var alpn: [String] = [QUICOptions.defaultALPN]
    /// Tailscale's MTU (1280) minus IPv6 (40) and UDP (8) headers, so packets never rely on
    /// path-MTU discovery inside the tunnel.
    public var maxUDPPayloadSize = 1232
    /// Advertised to the peer; a non-zero value is what turns QUIC datagrams on.
    public var maxDatagramFrameSize = 1200
    /// Our own limit on datagram payloads. The stack's `usableDatagramFrameSize` is not reliable.
    public var maxDatagramPayload = defaultMaxDatagramPayload
    /// The connection is dropped after this long without any packet. Milliseconds.
    public var idleTimeoutMilliseconds = 30_000
    /// Keep-alive interval in seconds, so a static screen doesn't hit the idle timeout. `nil` turns it off.
    public var keepAliveSeconds: Int? = 5
    /// How many streams the peer may have open towards us at once. The stack tops this up as
    /// streams finish, so it bounds concurrency, not the total.
    public var initialMaxBidirectionalStreams = 8
    public var initialMaxUnidirectionalStreams = 64
    /// Flow-control windows, in bytes. Large enough that a big keyframe doesn't stall.
    public var initialMaxData = 8 * 1024 * 1024
    public var initialMaxStreamData = 2 * 1024 * 1024
    /// How long `connect` waits for the handshake before throwing `TransportError.timedOut`.
    public var connectTimeout: Duration = .seconds(10)
    /// How long `listen` waits for the listener to become ready.
    public var listenTimeout: Duration = .seconds(5)
    /// Listener: how long an incoming connection may take to finish its handshake before it is dropped.
    public var acceptTimeout: Duration = .seconds(10)

    public init() {}
}
