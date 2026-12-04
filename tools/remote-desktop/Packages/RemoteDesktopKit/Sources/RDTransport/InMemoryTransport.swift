import Foundation
import RDSecurity
import Synchronization

/// A `Transport` that connects two endpoints inside one process, with no networking.
/// Used to test session logic deterministically.
public final class InMemoryTransport: Transport {
    public struct Options: Sendable {
        public var maxDatagramPayload: Int
        /// Return true to drop a datagram, to simulate loss. Called for every datagram sent.
        public var dropDatagram: (@Sendable (Data) -> Bool)?
        /// Return a delay to make the peer learn about a stream late, to simulate streams
        /// overtaking each other. Called with the ID of every stream opened (client-opened
        /// streams are 0, 4, 8, …; listener-side ones are 1, 5, 9, …).
        public var streamDelay: (@Sendable (UInt64) -> Duration?)?
        /// What the listener side reports as `peerFingerprint`: the certificate the client "presented".
        public var clientFingerprint: CertificateFingerprint?
        /// What the client side reports as `peerFingerprint`: the agent's certificate.
        public var agentFingerprint: CertificateFingerprint?
        /// What the listener side reports as `remoteAddress`.
        public var clientAddress: String?
        /// What the client side reports as `remoteAddress`.
        public var agentAddress: String?
        /// A slow link in both directions (M4): a send returns only as fast as this many bytes a
        /// second drain. `nil` does not limit. For a rate that changes during a test, wrap the
        /// transport in a `ThrottledTransport` instead.
        public var bytesPerSecond: Int?
        /// How long after it was sent a byte reaches the peer.
        public var latency: Duration = .zero

        public init(
            maxDatagramPayload: Int = defaultMaxDatagramPayload, dropDatagram: (@Sendable (Data) -> Bool)? = nil,
            streamDelay: (@Sendable (UInt64) -> Duration?)? = nil,
            clientFingerprint: CertificateFingerprint? = nil, agentFingerprint: CertificateFingerprint? = nil,
            clientAddress: String? = nil, agentAddress: String? = nil, bytesPerSecond: Int? = nil, latency: Duration = .zero
        ) {
            self.bytesPerSecond = bytesPerSecond
            self.latency = latency
            self.maxDatagramPayload = maxDatagramPayload
            self.dropDatagram = dropDatagram
            self.streamDelay = streamDelay
            self.clientFingerprint = clientFingerprint
            self.agentFingerprint = agentFingerprint
            self.clientAddress = clientAddress
            self.agentAddress = agentAddress
        }
    }

    private struct State {
        var listeners: [UInt16: InMemoryListener] = [:]
        var nextEphemeralPort: UInt16 = 49152
    }

    private let options: Options
    private let state = Mutex(State())

    public init(options: Options = Options()) {
        self.options = options
    }

    /// A transport that reaches the same listeners as this one, with other options. Lets two
    /// clients with different certificates or addresses connect to one listener.
    public func with(_ options: Options) -> any Transport {
        InMemoryPeerTransport(base: self, options: options)
    }

    /// Two connected connections, without a listener.
    public static func makePair(
        options: Options = Options()
    ) -> (client: any TransportConnection, server: any TransportConnection) {
        let pair = InMemoryConnection.makePair(options: options)
        return (pair.0, pair.1)
    }

    /// Connects to whichever listener of this transport is on `endpoint.port`. The host is ignored.
    public func connect(to endpoint: Endpoint) async throws -> any TransportConnection {
        try await connect(to: endpoint, options: options)
    }

    fileprivate func connect(to endpoint: Endpoint, options: Options) async throws -> any TransportConnection {
        guard let listener = state.withLock({ $0.listeners[endpoint.port] }) else {
            throw TransportError.connectFailed("nothing is listening on port \(endpoint.port)")
        }
        let (client, server) = InMemoryConnection.makePair(options: options)
        guard options.bytesPerSecond != nil || options.latency > .zero else {
            listener.accept(server)
            return client
        }
        let link = ThrottledTransport.Link(bytesPerSecond: options.bytesPerSecond, latency: options.latency)
        listener.accept(ThrottledTransport.throttle(server, link: link))
        return ThrottledTransport.throttle(client, link: link)
    }

    public func listen(on binding: ListenerBinding) async throws -> any TransportListener {
        try state.withLock { state in
            var requested = binding.port
            if requested == 0 {
                while state.listeners[state.nextEphemeralPort] != nil { state.nextEphemeralPort &+= 1 }
                requested = state.nextEphemeralPort
                state.nextEphemeralPort &+= 1
            }
            let port = requested
            guard state.listeners[port] == nil else {
                throw TransportError.listenFailed("port \(port) is in use")
            }
            let listener = InMemoryListener(port: port) { [weak self] in
                self?.state.withLock { $0.listeners[port] = nil }
            }
            state.listeners[port] = listener
            return listener
        }
    }
}

private struct InMemoryPeerTransport: Transport {
    let base: InMemoryTransport
    let options: InMemoryTransport.Options

    func connect(to endpoint: Endpoint) async throws -> any TransportConnection {
        try await base.connect(to: endpoint, options: options)
    }

    func listen(on binding: ListenerBinding) async throws -> any TransportListener {
        try await base.listen(on: binding)
    }
}

private final class InMemoryListener: TransportListener {
    let port: UInt16
    let connections: AsyncThrowingStream<any TransportConnection, any Error>
    let refusedHandshakes: AsyncStream<String?>
    private let refusalContinuation: AsyncStream<String?>.Continuation
    private let continuation: AsyncThrowingStream<any TransportConnection, any Error>.Continuation
    private let onStop: @Sendable () -> Void

    init(port: UInt16, onStop: @escaping @Sendable () -> Void) {
        self.port = port
        self.onStop = onStop
        (connections, continuation) = AsyncThrowingStream.makeStream()
        (refusedHandshakes, refusalContinuation) = AsyncStream.makeStream()
    }

    func accept(_ connection: any TransportConnection) {
        continuation.yield(connection)
    }

    func stop() async {
        onStop()
        continuation.finish()
        refusalContinuation.finish()
    }
}

private final class InMemoryConnection: TransportConnection {
    private struct State {
        weak var peer: InMemoryConnection?
        var nextStreamID: UInt64
        var closed = false
        var pipes: [InMemoryPipe] = []
    }

    let inboundStreams: AsyncThrowingStream<any TransportStream, any Error>
    let inboundDatagrams: AsyncStream<Data>
    let maxDatagramPayload: Int
    let peerFingerprint: CertificateFingerprint?
    let remoteAddress: String?

    private let streamContinuation: AsyncThrowingStream<any TransportStream, any Error>.Continuation
    private let datagramContinuation: AsyncStream<Data>.Continuation
    private let options: InMemoryTransport.Options
    private let state: Mutex<State>

    private init(
        options: InMemoryTransport.Options, firstStreamID: UInt64, peerFingerprint: CertificateFingerprint?,
        remoteAddress: String?
    ) {
        self.options = options
        self.peerFingerprint = peerFingerprint
        self.remoteAddress = remoteAddress
        maxDatagramPayload = options.maxDatagramPayload
        (inboundStreams, streamContinuation) = AsyncThrowingStream.makeStream()
        (inboundDatagrams, datagramContinuation) = AsyncStream.makeStream()
        state = Mutex(State(nextStreamID: firstStreamID))
    }

    static func makePair(options: InMemoryTransport.Options) -> (InMemoryConnection, InMemoryConnection) {
        // Like QUIC, the two sides number their streams from different bases so IDs never collide.
        let client = InMemoryConnection(
            options: options, firstStreamID: 0, peerFingerprint: options.agentFingerprint,
            remoteAddress: options.agentAddress)
        let server = InMemoryConnection(
            options: options, firstStreamID: 1, peerFingerprint: options.clientFingerprint,
            remoteAddress: options.clientAddress)
        client.state.withLock { $0.peer = server }
        server.state.withLock { $0.peer = client }
        return (client, server)
    }

    func openStream(_ direction: StreamDirection) async throws -> any TransportStream {
        let outbound = InMemoryPipe()
        let inbound: InMemoryPipe? = direction == .bidirectional ? InMemoryPipe() : nil
        let (id, peer) = try state.withLock { state in
            guard !state.closed, let peer = state.peer else { throw TransportError.connectionClosed }
            let id = state.nextStreamID
            state.nextStreamID += 4
            state.pipes.append(outbound)
            if let inbound { state.pipes.append(inbound) }
            return (id, peer)
        }
        let unidirectional = direction == .unidirectional
        let remote = InMemoryStream(id: id, isUnidirectional: unidirectional, sendPipe: inbound, receivePipe: outbound)
        guard peer.acceptStream(remote, pipes: [outbound] + (inbound.map { [$0] } ?? [])) else {
            throw TransportError.connectionClosed
        }
        return InMemoryStream(id: id, isUnidirectional: unidirectional, sendPipe: outbound, receivePipe: inbound)
    }

    private func acceptStream(_ stream: InMemoryStream, pipes: [InMemoryPipe]) -> Bool {
        let open = state.withLock { state in
            guard !state.closed else { return false }
            state.pipes.append(contentsOf: pipes)
            return true
        }
        guard open else { return false }
        if let delay = options.streamDelay?(stream.id) {
            let continuation = streamContinuation
            Task {
                try? await Task.sleep(for: delay)
                continuation.yield(stream)
            }
        } else {
            streamContinuation.yield(stream)
        }
        return true
    }

    func sendDatagram(_ data: Data) async throws {
        guard data.count <= maxDatagramPayload else {
            throw TransportError.datagramTooLarge(size: data.count, limit: maxDatagramPayload)
        }
        guard let peer = state.withLock({ $0.closed ? nil : $0.peer }) else {
            throw TransportError.connectionClosed
        }
        if options.dropDatagram?(data) == true { return }
        peer.datagramContinuation.yield(data)
    }

    func close(_ code: CloseCode) async {
        let peer = state.withLock { $0.peer }
        await shutDown(remote: false)
        await peer?.shutDown(remote: true)
    }

    private func shutDown(remote: Bool) async {
        let pipes: [InMemoryPipe]? = state.withLock { state in
            guard !state.closed else { return nil }
            state.closed = true
            state.peer = nil
            defer { state.pipes = [] }
            return state.pipes
        }
        guard let pipes else { return }
        for pipe in pipes { await pipe.fail() }
        datagramContinuation.finish()
        if remote {
            streamContinuation.finish(throwing: TransportError.connectionClosed)
        } else {
            streamContinuation.finish()
        }
    }
}

private struct InMemoryStream: TransportStream {
    let id: UInt64
    let isUnidirectional: Bool
    let sendPipe: InMemoryPipe?
    let receivePipe: InMemoryPipe?

    func send(_ data: Data, endOfStream: Bool) async throws {
        guard let sendPipe else { throw TransportError.streamClosed }
        try await sendPipe.write(data, endOfStream: endOfStream)
    }

    func receive(atMost: Int) async throws -> (data: Data, endOfStream: Bool) {
        guard let receivePipe else { throw TransportError.streamClosed }
        return try await receivePipe.read(atMost: atMost)
    }
}

/// One direction of a stream: an ordered byte buffer with a single reader.
private actor InMemoryPipe {
    private var buffer = Data()
    private var finished = false
    private var failed = false
    private var waiter: CheckedContinuation<Void, Never>?

    func write(_ data: Data, endOfStream: Bool) throws {
        if failed { throw TransportError.connectionClosed }
        guard !finished else { throw TransportError.streamClosed }
        buffer.append(data)
        if endOfStream { finished = true }
        wake()
    }

    func read(atMost: Int) async throws -> (data: Data, endOfStream: Bool) {
        while buffer.isEmpty, !finished, !failed {
            try Task.checkCancellation()
            await withTaskCancellationHandler {
                await withCheckedContinuation { waiter = $0 }
            } onCancel: {
                Task { await self.wake() }
            }
        }
        // Anything already delivered is still readable after the connection closes.
        if buffer.isEmpty {
            if finished { return (Data(), true) }
            throw TransportError.connectionClosed
        }
        let count = min(max(atMost, 1), buffer.count)
        let range = buffer.startIndex..<(buffer.startIndex + count)
        let chunk = Data(buffer[range])
        buffer.removeSubrange(range)
        return (chunk, finished && buffer.isEmpty)
    }

    func fail() {
        failed = true
        wake()
    }

    private func wake() {
        waiter?.resume()
        waiter = nil
    }
}
