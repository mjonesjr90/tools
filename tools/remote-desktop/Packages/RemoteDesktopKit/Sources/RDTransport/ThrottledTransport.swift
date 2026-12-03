import Foundation
import RDSecurity
import Synchronization

/// A `Transport` that behaves like a slow link: it wraps another transport and paces every send
/// on the connections it hands out (docs/M4-DESIGN.md §4.4).
///
/// A send returns only as fast as the simulated link drains, which is how a congested QUIC
/// connection looks to the sender; the bytes then reach the peer `latency` (plus up to `jitter`)
/// later. All streams of one connection share the link.
///
/// **Only this side's sends are shaped.** Wrap the transport of the side whose sending should be
/// slow: for video that is the agent's, so listen through it. The link can be changed while
/// connections are open (`link`), for a test that drops and restores the rate.
///
/// For tests and the Mac agent's loopback viewer. Not for production connections.
public final class ThrottledTransport: Transport {
    public struct Link: Sendable, Equatable {
        /// The link's rate. `nil` does not limit.
        public var bytesPerSecond: Int?
        /// How long after it was sent a byte reaches the peer. Does not hold up the sender.
        public var latency: Duration
        /// Extra delay, different for every send, between zero and this.
        public var jitter: Duration

        public init(bytesPerSecond: Int? = nil, latency: Duration = .zero, jitter: Duration = .zero) {
            self.bytesPerSecond = bytesPerSecond
            self.latency = latency
            self.jitter = jitter
        }

        public init(megabitsPerSecond: Double, latency: Duration = .zero, jitter: Duration = .zero) {
            self.init(bytesPerSecond: Int(megabitsPerSecond * 125_000), latency: latency, jitter: jitter)
        }

        public static let unlimited = Link()
        // Rough shapes for the loopback viewer's presets, not measurements.
        public static let wifi = Link(megabitsPerSecond: 80, latency: .milliseconds(3), jitter: .milliseconds(2))
        public static let goodCellular = Link(megabitsPerSecond: 20, latency: .milliseconds(25), jitter: .milliseconds(8))
        public static let poorCellular = Link(megabitsPerSecond: 1.5, latency: .milliseconds(70), jitter: .milliseconds(30))
        public static let relay = Link(megabitsPerSecond: 3, latency: .milliseconds(60), jitter: .milliseconds(15))
    }

    private let base: any Transport
    private let shared: SharedLink

    public init(_ base: any Transport, link: Link = .unlimited) {
        self.base = base
        shared = SharedLink(link)
    }

    /// The link's shape. A change applies to sends that start after it, on open connections too.
    public var link: Link {
        get { shared.link }
        set { shared.link = newValue }
    }

    public func connect(to endpoint: Endpoint) async throws -> any TransportConnection {
        ThrottledConnection(try await base.connect(to: endpoint), shared: shared)
    }

    public func listen(on binding: ListenerBinding) async throws -> any TransportListener {
        ThrottledListener(try await base.listen(on: binding), shared: shared)
    }

    /// Shapes the sends of one connection that already exists.
    public static func throttle(_ connection: any TransportConnection, link: Link) -> any TransportConnection {
        ThrottledConnection(connection, shared: SharedLink(link))
    }
}

/// The link's shape, shared by the transport and every connection it made.
private final class SharedLink: Sendable {
    private let value: Mutex<ThrottledTransport.Link>

    init(_ link: ThrottledTransport.Link) { value = Mutex(link) }

    var link: ThrottledTransport.Link {
        get { value.withLock { $0 } }
        set { value.withLock { $0 = newValue } }
    }
}

/// One connection's share of the link in one direction: a virtual clock that says when the bytes
/// handed in so far will have drained, and one queue that delivers what was delayed.
///
/// The queue is the connection's, not a stream's: a link is first in, first out, so jitter must
/// not let a later stream's bytes overtake an earlier one's (every video frame is its own stream).
private final class Pacer: Sendable {
    private struct Delivery: Sendable {
        var at: ContinuousClock.Instant
        var stream: any TransportStream
        var data: Data
        var endOfStream: Bool
    }

    private struct State {
        var freeAt: ContinuousClock.Instant?
        /// Set once anything was delayed: from then on everything goes through the queue, in order.
        var queue: AsyncStream<Delivery>.Continuation?
        var lastDeliveryAt: ContinuousClock.Instant?
    }

    private let shared: SharedLink
    private let state = Mutex(State())

    init(shared: SharedLink) { self.shared = shared }

    /// Sends `data` on `stream` as the link would: returns once the link has carried the bytes;
    /// they reach the peer after the link's latency.
    func send(_ data: Data, endOfStream: Bool, on stream: any TransportStream) async throws {
        let link = shared.link
        if let rate = link.bytesPerSecond, rate > 0, !data.isEmpty {
            let now = ContinuousClock.now
            let done = state.withLock { state in
                let start = max(state.freeAt ?? now, now)
                let end = start + .seconds(Double(data.count) / Double(rate))
                state.freeAt = end
                return end
            }
            try await Task.sleep(until: done, clock: .continuous)
        }
        let delay = link.jitter > .zero ? link.latency + link.jitter * Double.random(in: 0...1) : link.latency
        let queued = state.withLock { state in
            if state.queue == nil {
                guard delay > .zero else { return false }
                let (deliveries, continuation) = AsyncStream<Delivery>.makeStream()
                state.queue = continuation
                // Delivers in order, each piece at its time. A failed send is that stream's or the
                // connection's end, and the sender finds out on its own next call.
                Task {
                    for await delivery in deliveries {
                        try? await Task.sleep(until: delivery.at, clock: .continuous)
                        try? await delivery.stream.send(delivery.data, endOfStream: delivery.endOfStream)
                    }
                }
            }
            let at = max(ContinuousClock.now + delay, state.lastDeliveryAt ?? .now)
            state.lastDeliveryAt = at
            state.queue?.yield(Delivery(at: at, stream: stream, data: data, endOfStream: endOfStream))
            return true
        }
        if !queued {
            try await stream.send(data, endOfStream: endOfStream)
        }
    }

    deinit {
        state.withLock { $0.queue?.finish() }
    }
}

private final class ThrottledListener: TransportListener {
    let connections: AsyncThrowingStream<any TransportConnection, any Error>
    private let base: any TransportListener
    private let forwarder: Task<Void, Never>

    init(_ base: any TransportListener, shared: SharedLink) {
        self.base = base
        let (connections, continuation) = AsyncThrowingStream<any TransportConnection, any Error>.makeStream()
        self.connections = connections
        let inner = base.connections
        forwarder = Task {
            do {
                for try await connection in inner { continuation.yield(ThrottledConnection(connection, shared: shared)) }
                continuation.finish()
            } catch {
                continuation.finish(throwing: error)
            }
        }
    }

    var port: UInt16 { base.port }
    var refusedHandshakes: AsyncStream<String?> { base.refusedHandshakes }

    func stop() async {
        await base.stop()
    }

    deinit { forwarder.cancel() }
}

private final class ThrottledConnection: TransportConnection {
    let inboundStreams: AsyncThrowingStream<any TransportStream, any Error>
    private let base: any TransportConnection
    private let pacer: Pacer
    private let forwarder: Task<Void, Never>

    init(_ base: any TransportConnection, shared: SharedLink) {
        self.base = base
        let pacer = Pacer(shared: shared)
        self.pacer = pacer
        let (streams, continuation) = AsyncThrowingStream<any TransportStream, any Error>.makeStream()
        inboundStreams = streams
        let inner = base.inboundStreams
        forwarder = Task {
            do {
                // What this side sends back on a stream the peer opened crosses the same link.
                for try await stream in inner { continuation.yield(ThrottledStream(stream, pacer: pacer)) }
                continuation.finish()
            } catch {
                continuation.finish(throwing: error)
            }
        }
    }

    func openStream(_ direction: StreamDirection) async throws -> any TransportStream {
        ThrottledStream(try await base.openStream(direction), pacer: pacer)
    }

    func sendDatagram(_ data: Data) async throws { try await base.sendDatagram(data) }
    var inboundDatagrams: AsyncStream<Data> { base.inboundDatagrams }
    var maxDatagramPayload: Int { base.maxDatagramPayload }
    var peerFingerprint: CertificateFingerprint? { base.peerFingerprint }
    var remoteAddress: String? { base.remoteAddress }
    func close(_ code: CloseCode) async { await base.close(code) }
    func report() async -> TransportReport? { await base.report() }

    deinit { forwarder.cancel() }
}

private final class ThrottledStream: TransportStream {
    private let base: any TransportStream
    private let pacer: Pacer

    init(_ base: any TransportStream, pacer: Pacer) {
        self.base = base
        self.pacer = pacer
    }

    var id: UInt64 { base.id }
    var isUnidirectional: Bool { base.isUnidirectional }

    func send(_ data: Data, endOfStream: Bool) async throws {
        try await pacer.send(data, endOfStream: endOfStream, on: base)
    }

    func receive(atMost: Int) async throws -> (data: Data, endOfStream: Bool) {
        try await base.receive(atMost: atMost)
    }
}
