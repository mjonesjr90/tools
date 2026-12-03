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
        // Set when our verifier says no. A refusal ends the attempt at once: on macOS 27 the connection then
        // fails with a TLS error by itself, but on macOS 26 it can sit in `.preparing` until the connect timeout.
        let refused = Mutex(false)
        let (states, continuation) = AsyncStream<NetworkConnection<QUIC>.State>.makeStream()
        let quic = makeProtocol(isListener: false) {
            refused.withLock { $0 = true }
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
            if refused.withLock({ $0 }) { throw TransportError.connectFailed("the peer's certificate was refused") }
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
        // where M3's pinning takes effect: it supplies a different `PeerVerifier`.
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
    private let continuation: AsyncThrowingStream<any TransportConnection, any Error>.Continuation
    private let runTask: Mutex<Task<Void, Never>?>

    private init(
        port: UInt16, connections: AsyncThrowingStream<any TransportConnection, any Error>,
        continuation: AsyncThrowingStream<any TransportConnection, any Error>.Continuation, runTask: Task<Void, Never>
    ) {
        self.port = port
        self.connections = connections
        self.continuation = continuation
        self.runTask = Mutex(runTask)
    }

    static func start(_ listener: NetworkListener<QUIC>, options: QUICOptions) async throws -> QUICListener {
        let (connections, continuation) = AsyncThrowingStream<any TransportConnection, any Error>.makeStream()
        let (states, stateContinuation) = AsyncStream<NetworkListener<QUIC>.State>.makeStream()
        listener.onStateUpdate { _, state in stateContinuation.yield(state) }

        let runTask = Task {
            do {
                try await listener.run { connection in
                    // The connection outlives this handler: it lives as long as our wrapper does.
                    continuation.yield(QUICConnection(connection, options: options))
                }
                continuation.finish()
            } catch is CancellationError {
                continuation.finish()
            } catch {
                continuation.finish(throwing: TransportError.listenFailed(String(describing: error)))
            }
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
        return QUICListener(port: port, connections: connections, continuation: continuation, runTask: runTask)
    }

    func stop() async {
        let task = runTask.withLock { task in
            defer { task = nil }
            return task
        }
        task?.cancel()
        continuation.finish()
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

    private let streamContinuation: AsyncThrowingStream<any TransportStream, any Error>.Continuation
    private let datagramContinuation: AsyncStream<Data>.Continuation
    private let state: Mutex<State>

    init(_ connection: NetworkConnection<QUIC>, options: QUICOptions) {
        maxDatagramPayload = options.maxDatagramPayload
        (inboundStreams, streamContinuation) = AsyncThrowingStream.makeStream()
        (inboundDatagrams, datagramContinuation) = AsyncStream.makeStream()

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
            case .failed, .cancelled: self?.shutDown(closedByPeer: true)
            case .setup, .waiting, .preparing, .ready: break
            @unknown default: break
            }
        }
        // The state may have changed before the handler was installed.
        switch connection.state {
        case .failed, .cancelled: shutDown(closedByPeer: true)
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
