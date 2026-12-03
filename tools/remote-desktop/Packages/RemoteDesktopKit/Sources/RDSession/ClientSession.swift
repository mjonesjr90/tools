import Foundation
import RDMedia
import RDProtocol
import RDTransport

/// The viewer's side of a session: connects, runs the handshake, keeps measuring round-trip time,
/// and (from step 14) receives video.
///
/// Typical use:
/// ```swift
/// let session = ClientSession(transport: transport, endpoint: endpoint, configuration: .init(hello: hello))
/// Task { for await event in session.events { /* update UI */ } }
/// let reason = await session.run()     // returns when the session is over
/// ```
public actor ClientSession {
    public struct Configuration: Sendable {
        public var hello: Hello
        /// Request video as soon as the agent accepts. `nil` runs the control channel only.
        public var video: StartVideo?
        /// How long to wait for each handshake answer.
        public var handshakeTimeout: Duration
        public var pingInterval: Duration

        public init(
            hello: Hello, video: StartVideo? = nil, handshakeTimeout: Duration = .seconds(5),
            pingInterval: Duration = .seconds(1)
        ) {
            self.hello = hello
            self.video = video
            self.handshakeTimeout = handshakeTimeout
            self.pingInterval = pingInterval
        }
    }

    public enum State: Sendable, Equatable {
        case idle
        case connecting
        case handshaking
        /// Connected and accepted; no video requested.
        case ready(HelloAck)
        /// Video requested; waiting for the agent's configuration.
        case startingVideo(HelloAck)
        case streaming(HelloAck, VideoConfig)
        case ended(SessionEndReason)
    }

    public enum Event: Sendable, Equatable {
        case state(State)
        case roundTrip(RoundTrip)
    }

    /// State changes and measurements, in order. **Single consumer.** Finishes when the session ends.
    public nonisolated let events: AsyncStream<Event>

    public private(set) var state: State = .idle
    /// The most recent round-trip measurement, once the first pong has arrived.
    public var roundTrip: RoundTrip? { estimator.latest }

    private let transport: any Transport
    private let endpoint: Endpoint
    private let configuration: Configuration
    private let now: @Sendable () -> UInt64
    private let eventContinuation: AsyncStream<Event>.Continuation

    private var handshake = ClientHandshake()
    private var estimator = ClockOffsetEstimator()
    private var connection: (any TransportConnection)?
    private var control: FramedStream?
    private var endReason: SessionEndReason?
    private var stopRequested = false
    private var pingTask: Task<Void, Never>?
    private var timeoutTask: Task<Void, Never>?
    private var nextPingID: UInt32 = 0

    /// - Parameter now: The local clock in microseconds. Injectable for tests.
    public init(
        transport: any Transport, endpoint: Endpoint, configuration: Configuration,
        now: @escaping @Sendable () -> UInt64 = { MediaTimestamp.hostNow.microseconds }
    ) {
        self.transport = transport
        self.endpoint = endpoint
        self.configuration = configuration
        self.now = now
        (events, eventContinuation) = AsyncStream.makeStream()
    }

    /// Connects and runs the session until it ends. Call once.
    public func run() async -> SessionEndReason {
        guard case .idle = state else { return endReason ?? .stopped }
        if stopRequested { return finish(.stopped) }
        setState(.connecting)

        let connection: any TransportConnection
        do {
            connection = try await transport.connect(to: endpoint)
        } catch {
            return finish(endReason ?? .connectFailed(String(describing: error)))
        }
        self.connection = connection
        if stopRequested {
            await connection.close(.normal)
            return finish(.stopped)
        }

        do {
            let control = FramedStream(try await connection.openStream(.control, direction: .bidirectional))
            self.control = control
            setState(.handshaking)
            await perform(handshake.start(hello: configuration.hello, request: configuration.video))
            armTimeout()
            for try await message in control.controlMessages() {
                await handle(message)
                if endReason != nil { break }
            }
        } catch {
            // Falls through: without a recorded reason this is a lost connection.
        }

        pingTask?.cancel()
        timeoutTask?.cancel()
        await connection.close(.normal)
        return finish(endReason ?? .connectionLost)
    }

    /// Ends the session. `run()` returns `.stopped`.
    public func stop() async {
        stopRequested = true
        if endReason == nil { endReason = .stopped }
        if let control {
            try? await control.send(.bye(Bye(reason: "stopped")))
        }
        await connection?.close(.normal)
    }

    /// Asks for video, or changes the request, on an established session.
    public func requestVideo(_ request: StartVideo) async {
        await perform(handshake.requestVideo(request))
        armTimeout()
    }

    /// Asks the agent to make its next frame a keyframe. Ignored unless video is streaming.
    public func requestKeyframe(_ reason: RequestKeyframe.Reason) async {
        guard case .streaming(_, let config) = state, let control else { return }
        try? await control.send(.requestKeyframe(RequestKeyframe(streamID: config.streamID, reason: reason)))
    }

    // MARK: Messages

    private func handle(_ message: ControlMessage) async {
        switch message {
        case .ping(let ping):
            try? await control?.send(.pong(Pong(id: ping.id, sentAt: ping.sentAt, receivedAt: now())))
        case .pong(let pong):
            if let roundTrip = estimator.record(pong, now: now()) {
                eventContinuation.yield(.roundTrip(roundTrip))
            }
        case .bye(let bye):
            if endReason == nil { endReason = .peerSaidBye(bye.reason) }
        default:
            await perform(handshake.receive(message))
            armTimeout()
        }
    }

    private func perform(_ actions: [ClientHandshake.Action]) async {
        for action in actions {
            switch action {
            case .send(let message):
                try? await control?.send(message)
            case .established:
                startPinging()
            case .configured:
                break
            case .fail(let reject):
                if endReason == nil {
                    endReason = reject.code == .timeout ? .timedOut : .rejected(reject)
                }
                // Ends the message loop in `run()`.
                await connection?.close(reject.code == .timeout ? .normal : .protocolError)
            }
        }
        syncState()
    }

    private func syncState() {
        switch handshake.state {
        case .idle, .awaitingAck, .failed: break
        case .ready(let ack): setState(.ready(ack))
        case .awaitingConfig(let ack): setState(.startingVideo(ack))
        case .streaming(let ack, let config): setState(.streaming(ack, config))
        }
    }

    // MARK: Timers

    private func armTimeout() {
        timeoutTask?.cancel()
        timeoutTask = nil
        guard handshake.isWaiting, endReason == nil else { return }
        let timeout = configuration.handshakeTimeout
        timeoutTask = Task { [weak self] in
            do { try await Task.sleep(for: timeout) } catch { return }
            await self?.timeoutFired()
        }
    }

    private func timeoutFired() async {
        guard !Task.isCancelled else { return }
        await perform(handshake.timedOut())
    }

    private func startPinging() {
        guard pingTask == nil else { return }
        let interval = configuration.pingInterval
        pingTask = Task { [weak self] in
            while !Task.isCancelled {
                await self?.sendPing()
                do { try await Task.sleep(for: interval) } catch { return }
            }
        }
    }

    private func sendPing() async {
        guard let control, endReason == nil else { return }
        nextPingID &+= 1
        try? await control.send(.ping(Ping(id: nextPingID, sentAt: now())))
    }

    // MARK: State

    private func setState(_ newState: State) {
        guard newState != state else { return }
        state = newState
        eventContinuation.yield(.state(newState))
    }

    private func finish(_ reason: SessionEndReason) -> SessionEndReason {
        endReason = reason
        setState(.ended(reason))
        eventContinuation.finish()
        return reason
    }
}
