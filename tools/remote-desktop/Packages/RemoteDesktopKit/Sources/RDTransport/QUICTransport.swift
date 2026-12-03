import Foundation
import Network
import RDSecurity
import Security
import Synchronization

/// QUIC on Network.framework's structured-concurrency API (`NetworkListener` / `NetworkConnection`).
///
/// All use of that API is in this file. If it ever has to be replaced (see docs/M1-DESIGN.md §7),
/// nothing outside changes.
public struct QUICTransport: Transport {
    public let tls: TLSConfiguration
    public let options: QUICOptions

    public init(tls: TLSConfiguration, options: QUICOptions = QUICOptions()) {
        self.tls = tls
        self.options = options
    }

    // MARK: Connect

    public func connect(to endpoint: Endpoint) async throws -> any TransportConnection {
        guard let port = NWEndpoint.Port(rawValue: endpoint.port) else {
            throw TransportError.connectFailed("invalid port \(endpoint.port)")
        }
        // Set when our verifier says no, so the failure can be told apart from an unreachable peer.
        let refused = Flag()
        let (states, continuation) = AsyncStream<NetworkConnection<QUIC>.State>.makeStream()
        // A refusal ends the attempt at once. On macOS 27 the connection then fails with a TLS error by itself,
        // but on macOS 26 it can sit in `.preparing` until the connect timeout, which callers would read as an
        // unreachable peer instead of the wrong one.
        let quic = makeProtocol(isListener: false) {
            refused.set()
            continuation.finish()
        }
        let connection = NetworkConnection(to: .hostPort(host: NWEndpoint.Host(endpoint.host), port: port)) { quic }

        connection.onStateUpdate { _, state in continuation.yield(state) }
        _ = connection.start()

        do {
            try await withTimeout(options.connectTimeout) {
                for await state in states {
                    switch state {
                    case .ready:
                        return
                    case .failed(let error):
                        throw TransportError.connectFailed(String(describing: error))
                    case .cancelled:
                        throw TransportError.connectionClosed
                    case .waiting(let error):
                        // A TLS failure (for example the verifier refusing the peer) is final.
                        if case .tls = error {
                            throw TransportError.connectFailed(String(describing: error))
                        }
                        // Anything else can be transient (no route yet, VPN still coming up), so
                        // keep waiting until the connect timeout decides.
                        continue
                    case .setup, .preparing:
                        continue
                    @unknown default:
                        continue
                    }
                }
                throw TransportError.connectionClosed
            }
        } catch {
            continuation.finish()
            if refused.isSet { throw TransportError.peerNotTrusted }
            throw error
        }
        continuation.finish()
        return QUICConnection(connection, options: options)
    }

    // MARK: Listen

    public func listen(on binding: ListenerBinding) async throws -> any TransportListener {
        guard tls.identity != nil else { throw TransportError.missingIdentity }
        guard let port = NWEndpoint.Port(rawValue: binding.port) else {
            throw TransportError.listenFailed("invalid port \(binding.port)")
        }
        let quic = makeProtocol(isListener: true)
        var parameters = NWParametersBuilder<QUIC>.parameters { quic }
        switch binding {
        case .any:
            parameters = parameters.localPort(port)
        case .loopback:
            parameters = parameters.localEndpoint(.hostPort(host: "127.0.0.1", port: port))
        case .address(let address, _):
            parameters = parameters.localEndpoint(.hostPort(host: NWEndpoint.Host(address), port: port))
        }

        let listener: NetworkListener<QUIC>
        do {
            listener = try NetworkListener<QUIC>(using: parameters)
        } catch {
            throw TransportError.listenFailed(String(describing: error))
        }
        return try await QUICListener.start(listener, options: options)
    }

    // MARK: Protocol stack

    /// - Parameter onRefusal: Called when the verifier refuses the peer's certificate.
    private func makeProtocol(isListener: Bool, onRefusal: @escaping @Sendable () -> Void = {}) -> QUIC {
        var quic = QUIC(alpn: options.alpn)
            .maxUDPPayloadSize(options.maxUDPPayloadSize)
            .maxDatagramFrameSize(options.maxDatagramFrameSize)
            .idleTimeout(options.idleTimeoutMilliseconds)
            .initialMaxData(options.initialMaxData)
            .initialMaxStreamDataBidirectionalLocal(options.initialMaxStreamData)
            .initialMaxStreamDataBidirectionalRemote(options.initialMaxStreamData)
            .initialMaxStreamDataUnidirectional(options.initialMaxStreamData)
            .initialMaxBidirectionalStreams(options.initialMaxBidirectionalStreams)
            .initialMaxUnidirectionalStreams(options.initialMaxUnidirectionalStreams)

        if let identity = tls.identity {
            quic = quic.tls.localIdentity(identity.secIdentity)
        }
        // A listener only sees a peer certificate when it asks for one. This is the single place
        // where pinning takes effect, through the configuration's `PeerVerifier`.
        if !isListener || tls.requireClientCertificate {
            let verifier = tls.verifier
            quic = quic.tls.certificateValidator { _, trust in
                let trusted = await verifier.verify(certificateChain: certificateChainDER(of: trust))
                if !trusted { onRefusal() }
                return trusted
            }
        }
        if isListener && tls.requireClientCertificate {
            quic = quic.tls.peerAuthentication(.required)
        }
        return quic
    }
}

private final class Flag: Sendable {
    private let value = Atomic<Bool>(false)
    func set() { value.store(true, ordering: .relaxed) }
    var isSet: Bool { value.load(ordering: .relaxed) }
}

/// The IP literal of an endpoint, without port or interface scope. `nil` for a host name.
func ipLiteral(of endpoint: NWEndpoint?) -> String? {
    guard case .hostPort(let host, _) = endpoint else { return nil }
    switch host {
    case .ipv4(let address):
        return address.rawValue.map(String.init).joined(separator: ".")
    case .ipv6(let address):
        if let mapped = address.asIPv4 { return mapped.rawValue.map(String.init).joined(separator: ".") }
        var bytes = [UInt8](address.rawValue)
        var text = [CChar](repeating: 0, count: Int(INET6_ADDRSTRLEN))
        guard bytes.count == 16, inet_ntop(AF_INET6, &bytes, &text, socklen_t(text.count)) != nil else { return nil }
        return String(decoding: text.prefix { $0 != 0 }.map(UInt8.init(bitPattern:)), as: UTF8.self)
    case .name:
        return nil
    @unknown default:
        return nil
    }
}

/// The peer's certificates as DER, leaf first.
private func certificateChainDER(of trust: sec_trust_t) -> [Data] {
    let secTrust = sec_trust_copy_ref(trust).takeRetainedValue()
    let chain = SecTrustCopyCertificateChain(secTrust) as? [SecCertificate] ?? []
    return chain.map { SecCertificateCopyData($0) as Data }
}

// MARK: - Listener

private final class QUICListener: TransportListener {
    let port: UInt16
    let connections: AsyncThrowingStream<any TransportConnection, any Error>
    let refusedHandshakes: AsyncStream<String?>
    private let continuation: AsyncThrowingStream<any TransportConnection, any Error>.Continuation
    private let refusalContinuation: AsyncStream<String?>.Continuation
    private let runTask: Mutex<Task<Void, Never>?>

    private init(
        port: UInt16, connections: AsyncThrowingStream<any TransportConnection, any Error>,
        continuation: AsyncThrowingStream<any TransportConnection, any Error>.Continuation,
        refusedHandshakes: AsyncStream<String?>, refusalContinuation: AsyncStream<String?>.Continuation,
        runTask: Task<Void, Never>
    ) {
        self.port = port
        self.connections = connections
        self.continuation = continuation
        self.refusedHandshakes = refusedHandshakes
        self.refusalContinuation = refusalContinuation
        self.runTask = Mutex(runTask)
    }

    static func start(_ listener: NetworkListener<QUIC>, options: QUICOptions) async throws -> QUICListener {
        let (connections, continuation) = AsyncThrowingStream<any TransportConnection, any Error>.makeStream()
        // Refusals are only counted, so a consumer that is slow or absent must not make them pile up.
        let (refusals, refusalContinuation) = AsyncStream<String?>.makeStream(bufferingPolicy: .bufferingNewest(64))
        let (states, stateContinuation) = AsyncStream<NetworkListener<QUIC>.State>.makeStream()
        listener.onStateUpdate { _, state in stateContinuation.yield(state) }

        let runTask = Task {
            do {
                try await listener.run { connection in
                    // The listener hands a connection over before its handshake has finished, so
                    // before our verifier has judged the peer. Each waits on its own task: a
                    // handshake that stalls must not hold up the next connection.
                    Task {
                        await admit(connection, options: options, accepted: continuation, refused: refusalContinuation)
                    }
                }
                continuation.finish()
            } catch is CancellationError {
                continuation.finish()
            } catch {
                continuation.finish(throwing: TransportError.listenFailed(String(describing: error)))
            }
            refusalContinuation.finish()
            stateContinuation.finish()
        }

        do {
            try await withTimeout(options.listenTimeout) {
                for await state in states {
                    switch state {
                    case .ready:
                        return
                    case .failed(let error), .waiting(let error):
                        throw TransportError.listenFailed(String(describing: error))
                    case .cancelled:
                        throw TransportError.listenFailed("cancelled")
                    case .setup:
                        continue
                    @unknown default:
                        continue
                    }
                }
                throw TransportError.listenFailed("the listener stopped before it was ready")
            }
        } catch {
            runTask.cancel()
            throw error
        }
        guard let port = listener.port?.rawValue else {
            runTask.cancel()
            throw TransportError.listenFailed("the listener has no port")
        }
        return QUICListener(
            port: port, connections: connections, continuation: continuation, refusedHandshakes: refusals,
            refusalContinuation: refusalContinuation, runTask: runTask)
    }

    /// Waits for the handshake, then hands the connection out; one that fails is dropped and counted.
    private static func admit(
        _ connection: NetworkConnection<QUIC>, options: QUICOptions,
        accepted: AsyncThrowingStream<any TransportConnection, any Error>.Continuation,
        refused: AsyncStream<String?>.Continuation
    ) async {
        // The wrapper is what drives the connection (the handshake does not move until something
        // uses it), and the connection lives as long as the wrapper does.
        let wrapped = QUICConnection(connection, options: options)
        let handshake = wrapped.handshake
        let ready = try? await withTimeout(options.acceptTimeout) {
            for await ready in handshake { return ready }
            return false
        }
        if ready == true {
            accepted.yield(wrapped)
        } else {
            refused.yield(wrapped.remoteAddress ?? ipLiteral(of: connection.remoteEndpoint))
            await wrapped.close(.unauthorized)
        }
    }

    func stop() async {
        let task = runTask.withLock { task in
            defer { task = nil }
            return task
        }
        task?.cancel()
        continuation.finish()
        refusalContinuation.finish()
    }

    deinit {
        runTask.withLock { $0?.cancel() }
    }
}

// MARK: - Connection

private final class QUICConnection: TransportConnection {
    private struct State {
        var connection: NetworkConnection<QUIC>?
        var inboundTask: Task<Void, Never>?
        var datagramTask: Task<Void, Never>?
        var datagrams: QUIC.Datagrams<QUICDatagram>?
    }

    let inboundStreams: AsyncThrowingStream<any TransportStream, any Error>
    let inboundDatagrams: AsyncStream<Data>
    let maxDatagramPayload: Int
    let remoteAddress: String?
    /// Listener side: one element, true once the handshake has finished (so the verifier has
    /// accepted the peer), false if the connection failed first.
    let handshake: AsyncStream<Bool>

    private let streamContinuation: AsyncThrowingStream<any TransportStream, any Error>.Continuation
    private let datagramContinuation: AsyncStream<Data>.Continuation
    private let state: Mutex<State>

    init(_ connection: NetworkConnection<QUIC>, options: QUICOptions) {
        maxDatagramPayload = options.maxDatagramPayload
        remoteAddress = ipLiteral(of: connection.currentPath?.remoteEndpoint) ?? ipLiteral(of: connection.remoteEndpoint)
        (inboundStreams, streamContinuation) = AsyncThrowingStream.makeStream()
        (inboundDatagrams, datagramContinuation) = AsyncStream.makeStream()
        let handshakeContinuation: AsyncStream<Bool>.Continuation
        (handshake, handshakeContinuation) = AsyncStream.makeStream(bufferingPolicy: .bufferingOldest(1))

        if let seconds = options.keepAliveSeconds {
            connection.keepalive = .seconds(seconds)
        }

        // Neither task may capture `self`: the connection must end when the wrapper is released.
        let streamContinuation = streamContinuation
        let datagramContinuation = datagramContinuation
        // This task is also the off switch. Network.framework has no explicit close; cancelling
        // the task that runs `inboundStreams` is what cancels the connection (verified).
        let inboundTask = Task<Void, Never> {
            do {
                try await connection.inboundStreams { stream in
                    // The stream stays usable after this handler returns (verified; see the design doc).
                    streamContinuation.yield(QUICStreamWrapper(stream))
                }
            } catch {}
        }
        let datagramTask = Task<Void, Never> {
            do {
                let flow = try await connection.datagrams
                while !Task.isCancelled {
                    datagramContinuation.yield(try await flow.receive().content)
                }
            } catch {}
            datagramContinuation.finish()
        }
        state = Mutex(State(connection: connection, inboundTask: inboundTask, datagramTask: datagramTask))

        // `inboundStreams` does not return when the peer goes away, so the state is how we find out.
        connection.onStateUpdate { [weak self] _, state in
            switch state {
            case .failed, .cancelled:
                handshakeContinuation.yield(false)
                self?.shutDown(closedByPeer: true)
            case .ready:
                handshakeContinuation.yield(true)
            case .setup, .waiting, .preparing: break
            @unknown default: break
            }
        }
        // The state may have changed before the handler was installed.
        switch connection.state {
        case .failed, .cancelled:
            handshakeContinuation.yield(false)
            shutDown(closedByPeer: true)
        case .ready:
            handshakeContinuation.yield(true)
        default: break
        }
    }

    var peerFingerprint: CertificateFingerprint? {
        guard let connection = state.withLock({ $0.connection }), connection.state == .ready else { return nil }
        var leaf: Data?
        _ = sec_protocol_metadata_access_peer_certificate_chain(connection.securityProtocolMetadata) { certificate in
            if leaf == nil {
                leaf = SecCertificateCopyData(sec_certificate_copy_ref(certificate).takeRetainedValue()) as Data
            }
        }
        return leaf.map(CertificateFingerprint.init(sha256OfDER:))
    }

    func openStream(_ direction: StreamDirection) async throws -> any TransportStream {
        guard let connection = state.withLock({ $0.connection }) else { throw TransportError.connectionClosed }
        do {
            let stream = try await connection.openStream(
                directionality: direction == .unidirectional ? .unidirectional : .bidirectional)
            return QUICStreamWrapper(stream, locallyOpened: true)
        } catch {
            throw mapError(error)
        }
    }

    func sendDatagram(_ data: Data) async throws {
        guard data.count <= maxDatagramPayload else {
            throw TransportError.datagramTooLarge(size: data.count, limit: maxDatagramPayload)
        }
        guard let connection = state.withLock({ $0.connection }) else { throw TransportError.connectionClosed }
        do {
            var flow = state.withLock { $0.datagrams }
            if flow == nil {
                let opened = try await connection.datagrams
                state.withLock { $0.datagrams = opened }
                flow = opened
            }
            try await flow?.send(data)
        } catch {
            throw mapError(error)
        }
    }

    /// The stack's smoothed round-trip time, from `NetworkConnection.dataTransferReport()`.
    ///
    /// Measured on macOS 27.2 (docs/M4-DESIGN.md §15): the call works on a QUIC connection, returns
    /// in well under a millisecond and can be repeated. The report it returns covers a
    /// zero-length interval (`duration` 0), so every byte and packet counter in it is 0,
    /// retransmissions included; only the round-trip times are live, in whole milliseconds.
    /// Hence no `retransmitFraction`, and `nil` when the time is 0 (loopback).
    func report() async -> TransportReport? {
        guard let connection = state.withLock({ $0.connection }), connection.state == .ready else { return nil }
        guard let report = try? await connection.dataTransferReport() else { return nil }
        let smoothed = report.aggregatePathReport.transportSmoothedRTT
        guard smoothed > 0, smoothed.isFinite else { return nil }
        return TransportReport(smoothedRttMs: smoothed * 1000)
    }

    func close(_ code: CloseCode) async {
        if let connection = state.withLock({ $0.connection }) {
            // Always pass a reason: the stack dereferences it, and a nil reason crashes.
            connection.applicationError = .init(code: code.rawValue, reason: String(describing: code))
        }
        shutDown(closedByPeer: false)
    }

    private func shutDown(closedByPeer: Bool) {
        let old = state.withLock { state in
            defer { state = State() }
            return state
        }
        guard old.connection != nil else { return }
        old.inboundTask?.cancel()
        old.datagramTask?.cancel()
        if closedByPeer {
            streamContinuation.finish(throwing: TransportError.connectionClosed)
        } else {
            streamContinuation.finish()
        }
        datagramContinuation.finish()
    }

    deinit {
        state.withLock { state in
            state.inboundTask?.cancel()
            state.datagramTask?.cancel()
        }
    }
}

private func mapError(_ error: any Error) -> any Error {
    if error is CancellationError || error is TransportError { return error }
    return TransportError.connectionClosed
}

// MARK: - Stream

private struct QUICStreamWrapper: TransportStream {
    let stream: QUIC.Stream<QUICStream>
    let id: UInt64
    let isUnidirectional: Bool
    /// For a unidirectional stream: whether this side is the sender.
    let locallyOpened: Bool

    init(_ stream: QUIC.Stream<QUICStream>, locallyOpened: Bool = false) {
        self.stream = stream
        self.locallyOpened = locallyOpened
        id = stream.streamID
        isUnidirectional = stream.directionality == .unidirectional
    }

    func send(_ data: Data, endOfStream: Bool) async throws {
        if isUnidirectional && !locallyOpened { throw TransportError.streamClosed }
        do {
            try await stream.send(data, endOfStream: endOfStream)
        } catch {
            throw mapError(error)
        }
    }

    func receive(atMost: Int) async throws -> (data: Data, endOfStream: Bool) {
        if isUnidirectional && locallyOpened { throw TransportError.streamClosed }
        do {
            let message = try await stream.receive(atLeast: 1, atMost: max(atMost, 1))
            // A cancelled receive returns an empty "end of stream" instead of throwing.
            try Task.checkCancellation()
            return (message.content, message.metadata.endOfStream)
        } catch {
            throw mapError(error)
        }
    }
}
