import Foundation
import RDProtocol
import RDSecurity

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

/// Which local address a listener binds to.
public enum ListenerBinding: Sendable, Hashable {
    /// Every interface. M1 only; M3 switches to `.address` with the Tailscale IP.
    case any(port: UInt16)
    /// `127.0.0.1` only. Port 0 picks a free port; read it back from `TransportListener.port`.
    case loopback(port: UInt16)
    /// One specific local address, for example the Mac's `100.x.y.z` Tailscale address.
    case address(String, port: UInt16)

    public var port: UInt16 {
        switch self {
        case .any(let port), .loopback(let port), .address(_, let port): port
        }
    }
}

/// Why a connection was closed. Raw values are sent to the peer as the QUIC application error code.
public enum CloseCode: UInt64, Sendable {
    case normal = 0
    case protocolError = 1
    case versionMismatch = 2
    case busy = 3
    case unauthorized = 4
    case internalError = 5
}

public enum StreamDirection: Sendable, Hashable {
    /// Both sides can send.
    case bidirectional
    /// Only the side that opened the stream can send.
    case unidirectional
}

public enum TransportError: Error, Equatable {
    /// The connection is gone, closed by either side or lost.
    case connectionClosed
    /// The stream cannot be used that way: sending after FIN, or the wrong direction of a unidirectional stream.
    case streamClosed
    case timedOut
    case connectFailed(String)
    /// `connect` failed because **our** verifier refused the certificate the peer presented:
    /// whoever answered is not the peer we pinned.
    case peerNotTrusted
    /// The peer refused **our** certificate during the TLS handshake.
    ///
    /// `QUICTransport` never reports this: in TLS 1.3 the client's handshake finishes before the
    /// agent has judged its certificate, and the close that follows reaches Network.framework as
    /// the same `ENOTCONN` as any other close by the peer (verified on macOS 27.2). `ClientSession`
    /// recognises a refusal by its timing instead. The case exists for transports that can tell.
    case rejectedByPeer
    case listenFailed(String)
    /// The listener needs a `TLSIdentity`.
    case missingIdentity
    case datagramTooLarge(size: Int, limit: Int)
    /// A peer sent more than the caller allowed.
    case limitExceeded(limit: Int)
}

/// Makes connections. The apps and the sessions see only these protocols, so the QUIC
/// implementation, an in-memory one for tests, or later an embedded-Tailscale one are interchangeable.
public protocol Transport: Sendable {
    func connect(to endpoint: Endpoint) async throws -> any TransportConnection
    /// Returns once the listener is ready to accept.
    func listen(on binding: ListenerBinding) async throws -> any TransportListener
}

public protocol TransportListener: Sendable {
    /// The port actually bound (useful after asking for port 0).
    var port: UInt16 { get }
    /// Incoming connections. **Single consumer.** Finishes after `stop()`.
    ///
    /// Only connections whose handshake has finished are handed out. With
    /// `TLSConfiguration.requireClientCertificate`, that means the verifier has accepted the peer.
    var connections: AsyncThrowingStream<any TransportConnection, any Error> { get }
    /// One element for every connection that failed its handshake and was never handed out: the
    /// peer's address, if known. For rate-limited logging. **Single consumer.** Finishes after `stop()`.
    var refusedHandshakes: AsyncStream<String?> { get }
    /// Stops accepting. Connections already handed out stay open until they are closed.
    func stop() async
}

public protocol TransportConnection: Sendable {
    func openStream(_ direction: StreamDirection) async throws -> any TransportStream
    /// Streams opened by the peer. **Single consumer.** Finishes, usually by throwing
    /// `TransportError.connectionClosed`, when the connection ends.
    var inboundStreams: AsyncThrowingStream<any TransportStream, any Error> { get }

    /// Sends one unreliable datagram. Throws `datagramTooLarge` over `maxDatagramPayload`.
    func sendDatagram(_ data: Data) async throws
    /// Datagrams from the peer. **Single consumer.**
    var inboundDatagrams: AsyncStream<Data> { get }
    /// The largest datagram that fits in one packet inside Tailscale's 1280-byte MTU.
    var maxDatagramPayload: Int { get }

    /// The fingerprint of the certificate the peer presented, if any.
    var peerFingerprint: CertificateFingerprint? { get }
    /// The peer's IP address as a literal without port or scope (`100.101.102.103`, `fd7a:115c:a1e0::1`),
    /// or `nil` if the transport does not know it.
    var remoteAddress: String? { get }

    /// Closes the connection and everything on it. Safe to call more than once.
    func close(_ code: CloseCode) async

    /// What the transport has measured, or `nil` if it measures nothing or the connection is
    /// gone. May be asked about once a second. The default returns `nil`.
    func report() async -> TransportReport?
}

/// What the transport itself has measured about a connection, where it can (M4). Every field is
/// optional: a transport reports what it knows.
public struct TransportReport: Sendable, Equatable {
    /// The transport's smoothed round-trip time, in milliseconds.
    public var smoothedRttMs: Double?
    /// Retransmitted bytes as a share of the bytes sent since the previous report (the first
    /// report covers the connection so far). `nil` when nothing was sent in between.
    public var retransmitFraction: Double?

    public init(smoothedRttMs: Double? = nil, retransmitFraction: Double? = nil) {
        self.smoothedRttMs = smoothedRttMs
        self.retransmitFraction = retransmitFraction
    }
}

public protocol TransportStream: Sendable {
    var id: UInt64 { get }
    var isUnidirectional: Bool { get }
    /// Sends `data`. With `endOfStream` the sending side is finished (FIN); the peer can still send
    /// on a bidirectional stream.
    func send(_ data: Data, endOfStream: Bool) async throws
    /// Waits for up to `atMost` bytes. `endOfStream` is true once the peer has finished and
    /// everything has been read; the returned data may be empty in that case.
    func receive(atMost: Int) async throws -> (data: Data, endOfStream: Bool)
}

/// The default for `TransportConnection.maxDatagramPayload`. Tailscale's MTU is 1280; after IPv6,
/// UDP and QUIC overhead about 1190 bytes remain, and this leaves a margin.
public let defaultMaxDatagramPayload = 1150

extension TransportStream {
    public func send(_ data: Data) async throws {
        try await send(data, endOfStream: false)
    }

    /// Reads until the peer finishes the stream.
    /// - Throws: `TransportError.limitExceeded` if the peer sends more than `limit` bytes.
    public func readToEnd(limit: Int) async throws -> Data {
        var result = Data()
        while true {
            let chunk = try await receive(atMost: 64 * 1024)
            result.append(chunk.data)
            guard result.count <= limit else { throw TransportError.limitExceeded(limit: limit) }
            if chunk.endOfStream { return result }
        }
    }

    /// Reads the one-byte `StreamKind` that starts every stream.
    /// - Returns: The raw byte, so the caller can drain and ignore kinds it doesn't know, or `nil`
    ///   if the peer finished the stream without sending anything.
    public func readKindByte() async throws -> UInt8? {
        while true {
            let chunk = try await receive(atMost: 1)
            if let byte = chunk.data.first { return byte }
            if chunk.endOfStream { return nil }
        }
    }
}

extension TransportConnection {
    public func report() async -> TransportReport? { nil }

    /// Opens a stream and writes its `StreamKind` byte.
    public func openStream(_ kind: StreamKind, direction: StreamDirection) async throws -> any TransportStream {
        let stream = try await openStream(direction)
        try await stream.send(Data([kind.rawValue]), endOfStream: false)
        return stream
    }
}
