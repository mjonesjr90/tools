import CoreGraphics
import Foundation
import RDInput
import RDMedia
import RDProtocol
import RDTransport
import Synchronization

/// The viewer's side of a session: connects, runs the handshake, keeps measuring round-trip time,
/// and receives video, handing frames out in order.
///
/// Typical use:
/// ```swift
/// let session = ClientSession(transport: transport, endpoint: endpoint, configuration: .init(hello: hello, video: request))
/// Task { for await event in session.events { /* update UI */ } }
/// Task { for await frame in session.frames { /* decode and display */ } }
/// let reason = await session.run()     // returns when the session is over
/// ```
///
/// Frames arrive one per stream and can overtake each other; the session reorders them, and when
/// one is missing for too long it asks the agent for a keyframe by itself.
public actor ClientSession {
    public struct Configuration: Sendable {
        public var hello: Hello
        /// Request video as soon as the agent accepts. `nil` runs the control channel only.
        public var video: StartVideo?
        /// How long to wait for each handshake answer.
        public var handshakeTimeout: Duration
        public var pingInterval: Duration
        /// How patiently out-of-order frames are waited for.
        public var reorder: FrameReorderBuffer.Configuration
        /// How often `ClientStats` are sent to the agent and published on `stats` while streaming.
        public var statsInterval: Duration
        /// How many in-order frames may wait in `frames` for the consumer. When it is full, new
        /// frames are discarded and a keyframe is requested once there is room again.
        public var frameBufferLimit: Int
        /// A connection that the agent closes this soon after it was made, before answering the
        /// hello, is taken as the agent refusing this device's certificate (`.notPaired`). The
        /// transport cannot tell a refusal from any other close, so timing has to.
        public var refusalWindow: Duration
        /// Send `startVideo` right behind `hello` instead of waiting for the ack (M4): one round
        /// trip less to the first frame. Works with every agent; `false` keeps the M3 order.
        public var pipelineStart = true
        /// What the agent may send of its clipboard unasked (M7). `nil` sends no policy, and the
        /// agent then pushes nothing; `setClipboardPolicy` changes it during the session.
        public var clipboardPolicy: ClipboardPolicy?
        /// The most this side accepts from the agent's clipboard.
        public var clipboardLimits = ClipboardLimits()
        /// The pace of a clipboard transfer to the agent, in bits per second, so that key and
        /// pointer events keep moving beside it. `nil` does not pace.
        public var clipboardUploadBitrate: Int? = 4_000_000
        /// How long a clipboard transfer waits for the agent's answer.
        public var clipboardAckTimeout: Duration = .seconds(10)

        public init(
            hello: Hello, video: StartVideo? = nil, handshakeTimeout: Duration = .seconds(5),
            pingInterval: Duration = .seconds(1), reorder: FrameReorderBuffer.Configuration = .init(),
            statsInterval: Duration = .seconds(1), frameBufferLimit: Int = 120, refusalWindow: Duration = .seconds(2)
        ) {
            self.refusalWindow = refusalWindow
            self.hello = hello
            self.video = video
            self.handshakeTimeout = handshakeTimeout
            self.pingInterval = pingInterval
            self.reorder = reorder
            self.statsInterval = statsInterval
            self.frameBufferLimit = max(frameBufferLimit, 1)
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
        /// The agent could not start video (it says why). The session stays connected in `.ready`;
        /// call `requestVideo` to try again.
        case videoFailed(VideoFailed)
        /// Whether the agent can inject input (and why not). Sent once after the handshake when
        /// both sides list the `"input"` feature, and again whenever it changes.
        case inputStatus(InputStatus)
        /// Where the Mac's pointer is, and the `seq` of the last input event the agent applied.
        case cursor(CursorReport)
    }

    /// State changes and measurements, in order. **Single consumer.** Finishes when the session ends.
    public nonisolated let events: AsyncStream<Event>

    /// Video frames in `frameID` order, ready to decode: the first frame, and the first frame
    /// after any gap, is always a keyframe. **Single consumer.** Finishes when the session ends.
    public nonisolated let frames: AsyncStream<EncodedFrame>

    /// Video statistics, published every `Configuration.statsInterval` while streaming. Only the
    /// latest value is kept for a slow consumer. **Single consumer.** Finishes when the session ends.
    public nonisolated let stats: AsyncStream<ClientStats>

    /// What the agent says about its side of the link (M4): target and sent bitrate, frame rate,
    /// path, rate-control state. About once a second while streaming, from an agent that has it,
    /// and only if this side's `Hello` lists `Capabilities.agentStatsFeature`. Only the latest
    /// value is kept for a slow consumer. **Single consumer.** Finishes when the session ends.
    public nonisolated let agentStats: AsyncStream<AgentStats>

    /// Clipboard traffic (M7): what arrived from the Mac, what became of what was sent, and the
    /// agent's `clipboardStatus`. Types and sizes only, never contents. **Single consumer.**
    /// Finishes when the session ends.
    public nonisolated let clipboardEvents: AsyncStream<ClipboardEvent>

    /// The agent's latest `clipboardStatus`, or `nil` if clipboards are not shared in this session
    /// (the agent has none, this side's hello did not list `"clipboard"`, or no clipboard was given).
    public private(set) var clipboardStatus: ClipboardStatus?
    /// True once the handshake has found that both sides share clipboards.
    public var isClipboardNegotiated: Bool { clipboardChannel != nil }

    public private(set) var state: State = .idle
    /// The agent's latest `inputStatus`, or `nil` if it has not sent one (it has no input support,
    /// or this side's hello did not list `"input"`).
    public private(set) var inputStatus: InputStatus?
    /// The most recent round-trip measurement, once the first pong has arrived.
    public var roundTrip: RoundTrip? { estimator.latest }

    /// The endpoint the session is connected through, once it is. With several endpoints the app
    /// can remember which one worked.
    public private(set) var connectedEndpoint: Endpoint?
    /// How long this session took to get going, from the start of `run()` (M4).
    public private(set) var timeline = ConnectTimeline()
    private var runStartedAt: ContinuousClock.Instant?

    private let transport: any Transport
    private let endpoints: [Endpoint]
    /// Set once the agent has sent anything on the control stream.
    private var agentAnswered = false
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

    private let frameContinuation: AsyncStream<EncodedFrame>.Continuation
    private let statsContinuation: AsyncStream<ClientStats>.Continuation
    private let agentStatsContinuation: AsyncStream<AgentStats>.Continuation
    private let clipboardContinuation: AsyncStream<ClipboardEvent>.Continuation
    private let clipboard: (any LocalClipboard)?
    private var clipboardChannel: ClipboardChannel?
    private var clipboardPolicy: ClipboardPolicy?
    private var reorder: FrameReorderBuffer
    private var inboundTask: Task<Void, Never>?
    private var videoTimerTask: Task<Void, Never>?
    private var counters = ClientStats()
    private var overflowDropped: UInt64 = 0
    private var smoothedLatencyMs: Double?
    private var lastStatsSent: ContinuousClock.Instant?
    private var network: String?
    private var constrained: Bool?

    private struct InputState {
        var outbox = InputOutbox()
        /// False until the input stream is open, and again once it has failed: events are dropped.
        var isOpen = false
        var predictor = CursorPredictor()
        var shapes: [UInt16: CursorShape] = [:]
        var cursorLocal = false
    }
    private let input = Mutex(InputState())
    /// More pointer images than an agent keeps IDs for; reaching it empties the cache.
    private static let maxCursorShapes = 64
    /// Wakes the input sender. One pending wake-up is enough, however many events are waiting.
    private let inputSignal: AsyncStream<Void>
    private let inputSignalContinuation: AsyncStream<Void>.Continuation
    private var inputTask: Task<Void, Never>?

    /// - Parameter now: The local clock in microseconds. Injectable for tests.
    public init(
        transport: any Transport, endpoint: Endpoint, configuration: Configuration,
        clipboard: (any LocalClipboard)? = nil,
        now: @escaping @Sendable () -> UInt64 = { MediaTimestamp.hostNow.microseconds }
    ) {
        self.init(
            transport: transport, endpoints: [endpoint], configuration: configuration, clipboard: clipboard, now: now)
    }

    /// - Parameters:
    ///   - endpoints: Where the agent may be, tried in order until one connects: its Tailscale
    ///     address, then its MagicDNS name (`PairedHost.endpoints`).
    ///   - clipboard: This device's pasteboard (M7). The Mac's copies are written to it, when the
    ///     agent shares clipboards and `configuration.hello` lists `Capabilities.clipboardFeature`.
    ///   - now: The local clock in microseconds. Injectable for tests.
    public init(
        transport: any Transport, endpoints: [Endpoint], configuration: Configuration,
        clipboard: (any LocalClipboard)? = nil,
        now: @escaping @Sendable () -> UInt64 = { MediaTimestamp.hostNow.microseconds }
    ) {
        self.clipboard = clipboard
        clipboardPolicy = configuration.clipboardPolicy
        (clipboardEvents, clipboardContinuation) = AsyncStream.makeStream(bufferingPolicy: .bufferingNewest(16))
        self.transport = transport
        self.endpoints = endpoints
        self.configuration = configuration
        self.now = now
        reorder = FrameReorderBuffer(configuration: configuration.reorder)
        (events, eventContinuation) = AsyncStream.makeStream()
        (frames, frameContinuation) = AsyncStream.makeStream(
            bufferingPolicy: .bufferingOldest(configuration.frameBufferLimit))
        (stats, statsContinuation) = AsyncStream.makeStream(bufferingPolicy: .bufferingNewest(1))
        (agentStats, agentStatsContinuation) = AsyncStream.makeStream(bufferingPolicy: .bufferingNewest(1))
        (inputSignal, inputSignalContinuation) = AsyncStream.makeStream(bufferingPolicy: .bufferingNewest(1))
    }

    /// Connects and runs the session until it ends. Call once.
    public func run() async -> SessionEndReason {
        guard case .idle = state else { return endReason ?? .stopped }
        if stopRequested { return finish(.stopped) }
        runStartedAt = .now
        setState(.connecting)

        var attempt: (any TransportConnection)?
        var failure = SessionEndReason.connectFailed("no endpoint")
        for endpoint in endpoints {
            do {
                attempt = try await transport.connect(to: endpoint)
                connectedEndpoint = endpoint
                break
            } catch TransportError.peerNotTrusted {
                // Somebody else answered there. The next endpoint (the name) may still be the right Mac.
                failure = .agentIdentityMismatch
            } catch TransportError.rejectedByPeer {
                failure = .notPaired
                break
            } catch {
                // A wrong certificate seen at one address says more than another being unreachable.
                if failure != .agentIdentityMismatch { failure = .connectFailed(String(describing: error)) }
            }
            if stopRequested { break }
        }
        guard let connection = attempt else {
            return finish(endReason ?? failure)
        }
        self.connection = connection
        mark(\.connectedMs)
        let connectedAt = ContinuousClock.now
        if stopRequested {
            await connection.close(.normal)
            return finish(.stopped)
        }

        inboundTask = Task { await self.receiveStreams(from: connection) }
        do {
            let control = FramedStream(try await connection.openStream(.control, direction: .bidirectional))
            self.control = control
            setState(.handshaking)
            await perform(handshake.start(
                    hello: configuration.hello, request: configuration.video, pipelined: configuration.pipelineStart))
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
        videoTimerTask?.cancel()
        input.withLock { $0.isOpen = false }
        inputSignalContinuation.finish()
        await clipboardChannel?.close()
        await connection.close(.normal)
        // Closing ends the inbound streams; cancelling covers a transport that is slow to say so.
        inboundTask?.cancel()
        inputTask?.cancel()
        if endReason == nil, !agentAnswered, ContinuousClock.now - connectedAt < configuration.refusalWindow {
            // Closed straight after the TLS handshake, without a word: the agent refused our certificate.
            return finish(.notPaired)
        }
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

    /// Queues one input event for the agent. Synchronous and never waits, so touch and key
    /// handlers on the main actor can call it directly.
    ///
    /// Events go out in order on the input stream. While a send is in flight, waiting moves and
    /// scrolls merge (`InputOutbox`), so a slow link carries fewer, larger steps. Events are
    /// **dropped** while there is no input stream: before the handshake, after the session ends,
    /// or when either side's capabilities lack the `"input"` feature (this side's `Hello` must
    /// list `Capabilities.inputFeature`).
    public nonisolated func sendInput(_ event: InputEvent) {
        let queued = input.withLock { state in
            guard state.isOpen else { return false }
            state.outbox.enqueue(event)
            return true
        }
        if queued { inputSignalContinuation.yield() }
    }

    /// The `seq` of the newest input event handed to the transport (0 before the first). Compare
    /// with `CursorReport.ackSeq` to see how far behind the agent is.
    ///
    /// Sequence numbers are assigned when events leave the outbox, after merging, so right after
    /// `sendInput` this may not cover the new event yet: check `hasPendingInput` too.
    public nonisolated var inputSeq: UInt32 { input.withLock { $0.outbox.lastSeq } }

    /// True while events are waiting for the sender and have no sequence number yet. Everything
    /// sent so far has been applied by the agent once this is false and a `CursorReport.ackSeq`
    /// has reached `inputSeq`.
    public nonisolated var hasPendingInput: Bool { input.withLock { !$0.outbox.isEmpty } }

    // MARK: Local cursor (M4)

    /// Where to draw the Mac's pointer when the stream has none in it.
    public struct CursorState: Sendable, Equatable {
        /// Normalized 0…1 over the streamed display.
        public var x: Double
        public var y: Double
        /// The Mac's pointer is on the streamed display, as of the agent's last report.
        public var visible: Bool
        /// Look the image up with `cursorShape(_:)`. 0, or an ID without a shape: draw the arrow.
        public var shapeID: UInt16

        public init(x: Double, y: Double, visible: Bool, shapeID: UInt16) {
            self.x = x
            self.y = y
            self.visible = visible
            self.shapeID = shapeID
        }
    }

    /// The pointer's position **predicted** from the agent's last report and every move sent or
    /// queued since (`CursorPredictor`), so it follows the finger without waiting for a round
    /// trip. `nil` before the agent's first report and while the pointer is on another display.
    /// Cheap and lock-protected: read it once per display frame.
    public nonisolated var cursor: CursorState? {
        input.withLock { state in
            guard let position = state.predictor.position(adding: state.outbox.waiting) else { return nil }
            return CursorState(
                x: position.x, y: position.y, visible: state.predictor.isVisible, shapeID: state.predictor.shapeID)
        }
    }

    /// A pointer image the agent has sent in this session.
    public nonisolated func cursorShape(_ id: UInt16) -> CursorShape? {
        input.withLock { $0.shapes[id] }
    }

    /// The current stream has no pointer in it (`VideoConfig.cursor == "local"`): draw `cursor`.
    /// False while no video is streaming.
    public nonisolated var isCursorLocal: Bool { input.withLock { $0.cursorLocal } }

    // MARK: Clipboard (M7)

    /// Tells the agent whether it may send the Mac's copies unasked, and how much of them. Call it
    /// when the setting or the network changes; before the handshake it is kept and sent then.
    public func setClipboardPolicy(_ policy: ClipboardPolicy) async {
        guard policy != clipboardPolicy else { return }
        clipboardPolicy = policy
        guard clipboardChannel != nil, endReason == nil else { return }
        try? await control?.send(.clipboardPolicy(policy))
    }

    /// Sends this device's clipboard to the Mac. The app reads it (the system Paste button, or
    /// `UIPasteboard` when the user allows that) and passes what it read.
    /// - Parameters:
    ///   - changeCount: The pasteboard's change count when `content` was read.
    ///   - limits: The most to send; representations over a cap are left out.
    ///   - force: Send even if the Mac is known to hold this already (the user tapped Paste).
    /// - Returns: `.applied` or `.unchanged` when the Mac has it. `.unchanged` also for an echo
    ///   that was not sent; `.tooLarge`, `.refused`, `.superseded`; `.failed` when clipboards are
    ///   not shared in this session or the agent did not answer.
    @discardableResult
    public func sendClipboard(
        _ content: ClipboardContent, changeCount: Int, limits: ClipboardLimits = .init(), force: Bool = false
    ) async -> ClipboardAck.Result {
        guard let clipboardChannel, endReason == nil else { return .failed }
        return await clipboardChannel.send(
            content, changeCount: changeCount, reason: force ? .requested : .copy, limits: limits, force: force)
    }

    /// Asks the agent for the Mac's clipboard as it is now ("Get Mac Clipboard"). It arrives like
    /// any copy (`ClipboardEvent.received`); if there is nothing to send, `.requestFailed` says why.
    public func requestClipboard(limits: ClipboardLimits = .init()) async {
        guard clipboardChannel != nil, endReason == nil else { return }
        try? await control?.send(.clipboardRequest(ClipboardRequest(limits: limits)))
    }

    private func startClipboard(agent: Capabilities) async {
        guard clipboardChannel == nil, let clipboard, let connection,
            agent.features.contains(Capabilities.clipboardFeature),
            configuration.hello.capabilities.features.contains(Capabilities.clipboardFeature)
        else { return }
        var channel = ClipboardChannel.Configuration()
        channel.receiveLimits = configuration.clipboardLimits
        channel.ackTimeout = configuration.clipboardAckTimeout
        let rate = configuration.clipboardUploadBitrate.map { $0 / 8 }
        let created = ClipboardChannel(
            connection: connection, clipboard: clipboard, configuration: channel, events: clipboardContinuation,
            pace: { rate }, sendControl: { [weak self] in await self?.sendControl($0) })
        clipboardChannel = created
        await created.start()
        // The agent sends nothing before it has a policy, so the channel is ready for its first stream.
        if let clipboardPolicy { try? await control?.send(.clipboardPolicy(clipboardPolicy)) }
    }

    private func sendControl(_ message: ControlMessage) async {
        guard endReason == nil else { return }
        try? await control?.send(message)
    }

    private func clipboardChannelForStream() -> ClipboardChannel? { clipboardChannel }

    /// Asks for video, or changes the request, on an established session.
    public func requestVideo(_ request: StartVideo) async {
        await perform(handshake.requestVideo(request))
        armTimeout()
    }

    /// Stops video but keeps the connection, the input stream and the pings (M4): for a short
    /// stay in the background. The session goes back to `.ready`; `requestVideo` resumes with a
    /// keyframe. Does nothing unless video is running or starting, and nothing against an agent
    /// that does not list the `"stopVideo"` feature (disconnect instead, as M3 does).
    public func stopVideo() async {
        await perform(handshake.stopVideo())
        armTimeout()
    }

    /// Call when the decoder or display has lost sync (a decode error, or the app returning to
    /// the foreground with a flushed layer). Asks the agent to make its next frame a keyframe and
    /// withholds frames from `frames` until that keyframe arrives. Repeated calls within
    /// `Configuration.reorder.keyframeRequestInterval` send only one request. Ignored unless
    /// video is streaming.
    ///
    /// Gaps in the frame sequence need no call: the session requests those keyframes itself.
    public func requestKeyframe(_ reason: RequestKeyframe.Reason) async {
        guard case .streaming = state else { return }
        if reorder.awaitKeyframe(now: .now).contains(.requestKeyframe) {
            await sendKeyframeRequest(reason)
        }
    }

    /// Tells the agent what kind of network this device is on (M4): `"wifi"`, `"cellular"`,
    /// `"wired"`, `"other"`, or `nil` for unknown, and whether Low Data Mode is on. The agent
    /// lowers its bitrate ceiling on cellular and in Low Data Mode. Travels in `ClientStats`: at
    /// once while streaming, otherwise with the first stats of the next stream. An agent from
    /// before M4 ignores it.
    public func setNetwork(_ network: String?, constrained: Bool) async {
        guard network != self.network || constrained != self.constrained else { return }
        self.network = network
        self.constrained = constrained
        guard endReason == nil, case .streaming = state else { return }
        lastStatsSent = .now
        let stats = videoStats
        statsContinuation.yield(stats)
        try? await control?.send(.stats(stats))
    }

    /// The video counters so far.
    public var videoStats: ClientStats {
        var stats = counters
        stats.network = network
        stats.constrained = constrained
        stats.framesDropped = reorder.droppedCount + overflowDropped
        stats.latencyMs = smoothedLatencyMs ?? 0
        stats.rttMs = estimator.latest?.smoothedRttMs ?? 0
        return stats
    }

    /// Tell the session a frame from `frames` was handed to the display, so the statistics can
    /// count it and measure capture-to-display latency.
    public func noteDisplayed(_ frame: EncodedFrame) {
        counters.framesDisplayed += 1
        // Peer clock minus ours; without it the two clocks can't be compared.
        guard let offset = estimator.latest?.clockOffsetMicroseconds else { return }
        let capturedLocally = Int64(clamping: frame.captureTimestamp.microseconds) - offset
        let latencyMs = Double(Int64(clamping: now()) - capturedLocally) / 1000
        // Clock-offset error can push a tiny latency slightly negative; anything wilder is noise.
        guard latencyMs > -50, latencyMs < 10_000 else { return }
        let clamped = max(latencyMs, 0)
        smoothedLatencyMs = smoothedLatencyMs.map { $0 * 0.9 + clamped * 0.1 } ?? clamped
    }

    // MARK: Video

    private nonisolated func receiveStreams(from connection: any TransportConnection) async {
        await withDiscardingTaskGroup { group in
            do {
                for try await stream in connection.inboundStreams {
                    // One task per stream: a frame that is slow to arrive must not hold up the next.
                    group.addTask { await self.receive(stream) }
                }
            } catch {
                // The connection ended; `run()` reports why.
            }
        }
    }

    private nonisolated func receive(_ stream: any TransportStream) async {
        guard let kindByte = try? await stream.readKindByte() else { return }
        if StreamKind(rawValue: kindByte) == .clipboard, let channel = await clipboardChannelForStream() {
            await channel.serve(stream)
            return
        }
        guard StreamKind(rawValue: kindByte) == .video else {
            // A kind this build doesn't know or doesn't expect: drain and ignore, never fail the connection.
            while let chunk = try? await stream.receive(atMost: 64 * 1024), !chunk.endOfStream {}
            return
        }
        // A frame that is too large or malformed is dropped here. Its ID then never shows up,
        // which the reorder buffer treats like any other gap.
        guard let data = try? await stream.readToEnd(limit: VideoFrameCoding.maxFrameSize),
            let frame = try? VideoFrameCoding.decode(data)
        else { return }
        await received(frame, byteCount: data.count + 1)
    }

    private func received(_ frame: EncodedFrame, byteCount: Int) async {
        guard endReason == nil else { return }
        counters.framesReceived += 1
        counters.bytesReceived += UInt64(byteCount)
        await apply(reorder.insert(frame, now: .now))
    }

    private func apply(_ outputs: [FrameReorderBuffer.Output]) async {
        // Deliveries first and without suspending, so two batches can never interleave.
        var needsKeyframe = false
        var overflowed = false
        for output in outputs {
            switch output {
            case .deliver(let frame):
                if overflowed {
                    overflowDropped += 1
                } else if case .dropped = frameContinuation.yield(frame) {
                    // The consumer is not keeping up. Everything after a discarded frame is
                    // undecodable, so start again from a keyframe.
                    overflowed = true
                    overflowDropped += 1
                } else {
                    counters.lastFrameID = frame.frameID
                    mark(\.firstFrameMs)
                }
            case .requestKeyframe:
                needsKeyframe = true
            }
        }
        if overflowed, reorder.awaitKeyframe(now: .now).contains(.requestKeyframe) {
            needsKeyframe = true
        }
        if needsKeyframe { await sendKeyframeRequest(.gap) }
    }

    private func sendKeyframeRequest(_ reason: RequestKeyframe.Reason) async {
        guard case .streaming(_, let config) = state, let control else { return }
        counters.keyframeRequests += 1
        try? await control.send(.requestKeyframe(RequestKeyframe(streamID: config.streamID, reason: reason)))
    }

    /// Lets waiting frames time out, and publishes statistics, while video is streaming.
    private func startVideoTimer() {
        guard videoTimerTask == nil else { return }
        // A few checks per `maxWait`, as the reorder buffer asks.
        let interval = min(max(configuration.reorder.maxWait / 4, .milliseconds(10)), .milliseconds(100))
        videoTimerTask = Task { [weak self] in
            while !Task.isCancelled {
                do { try await Task.sleep(for: interval) } catch { return }
                await self?.videoTimerFired()
            }
        }
    }

    private func videoTimerFired() async {
        guard endReason == nil, case .streaming = state else { return }
        let now = ContinuousClock.now
        await apply(reorder.tick(now: now))
        if let lastStatsSent, now - lastStatsSent < configuration.statsInterval { return }
        lastStatsSent = now
        let stats = videoStats
        statsContinuation.yield(stats)
        try? await control?.send(.stats(stats))
    }

    // MARK: Input

    /// Opens the input stream if both sides speak it.
    private func startInput(agent: Capabilities) {
        guard inputTask == nil, let connection, agent.features.contains(Capabilities.inputFeature),
            configuration.hello.capabilities.features.contains(Capabilities.inputFeature)
        else { return }
        inputTask = Task { await self.runInput(on: connection) }
    }

    /// Sends queued events and receives cursor reports until the stream or the session ends.
    /// Runs outside the actor: nothing here waits for video or control work.
    private nonisolated func runInput(on connection: any TransportConnection) async {
        guard let stream = try? await connection.openStream(.input, direction: .bidirectional) else { return }
        input.withLock { $0.isOpen = true }
        let events = eventContinuation
        let reader = Task { [self] in
            // Large enough for a pointer image.
            var decoder = FrameDecoder(maxPayloadSize: InputCodec.maxAgentPayloadSize)
            while let chunk = try? await stream.receive(atMost: 64 * 1024) {
                guard let frames = try? decoder.append(chunk.data) else { return }
                // A shape comes before the first report that names it. Only the newest report
                // in a batch matters.
                let shapes = frames.compactMap { try? InputCodec.decodeShape($0) }
                let report = frames.reversed().lazy.compactMap({ try? InputCodec.decodeReport($0) }).first
                if !shapes.isEmpty || report != nil {
                    input.withLock { state in
                        for shape in shapes {
                            if state.shapes.count >= Self.maxCursorShapes, state.shapes[shape.id] == nil { state.shapes.removeAll() }
                            state.shapes[shape.id] = shape
                        }
                        if let report { state.predictor.received(report) }
                    }
                }
                if let report { events.yield(.cursor(report)) }
                if chunk.endOfStream { return }
            }
        }
        for await _ in inputSignal {
            // Everything that piled up while the previous send was in flight goes out as one write.
            let batch = input.withLock { state in
                // Numbered and handed to the predictor in one step: `cursor` never counts a move twice.
                let batch = state.outbox.drain()
                for item in batch { state.predictor.sent(seq: item.seq, item.event) }
                return batch
            }
            guard !batch.isEmpty else { continue }
            var data = Data()
            for item in batch { data.append(contentsOf: InputCodec.encode(item.event, seq: item.seq).encoded()) }
            do {
                try await stream.send(data)
            } catch {
                break
            }
        }
        input.withLock {
            $0.isOpen = false
            $0.outbox.removeAll()
            $0.predictor.reset()
        }
        reader.cancel()
    }

    // MARK: Messages

    private func handle(_ message: ControlMessage) async {
        agentAnswered = true
        switch message {
        case .ping(let ping):
            try? await control?.send(.pong(Pong(id: ping.id, sentAt: ping.sentAt, receivedAt: now())))
        case .pong(let pong):
            if let roundTrip = estimator.record(pong, now: now()) {
                eventContinuation.yield(.roundTrip(roundTrip))
            }
        case .bye(let bye):
            if endReason == nil { endReason = bye.reason == Bye.revoked ? .notPaired : .peerSaidBye(bye.reason) }
        case .inputStatus(let status):
            guard status != inputStatus else { break }
            inputStatus = status
            eventContinuation.yield(.inputStatus(status))
        case .agentStats(let stats):
            agentStatsContinuation.yield(stats)
        case .clipboardStatus(let status):
            guard clipboardChannel != nil, status != clipboardStatus else { break }
            clipboardStatus = status
            clipboardContinuation.yield(.status(status))
        case .clipboardAck(let ack):
            await clipboardChannel?.handle(ack)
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
            case .established(let ack):
                mark(\.establishedMs)
                startPinging()
                startInput(agent: ack.capabilities)
                await startClipboard(agent: ack.capabilities)
            case .configured:
                mark(\.configuredMs)
                startVideoTimer()
            case .videoFailed(let failure):
                // The state change (back to ready) is published first, so a consumer that resets
                // on state changes doesn't wipe the failure it is about to be told.
                syncState()
                eventContinuation.yield(.videoFailed(failure))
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

    /// Records the first time a point of the timeline is reached.
    private func mark(_ point: WritableKeyPath<ConnectTimeline, Double?>) {
        guard timeline[keyPath: point] == nil, let runStartedAt else { return }
        timeline[keyPath: point] = (ContinuousClock.now - runStartedAt).milliseconds
    }

    // MARK: State

    private func setState(_ newState: State) {
        guard newState != state else { return }
        state = newState
        input.withLock { input in
            if case .streaming(_, let config) = newState {
                input.cursorLocal = config.cursor == StartVideo.cursorLocal
                if let width = config.displayWidthPoints, let height = config.displayHeightPoints {
                    input.predictor.setDisplay(pointSize: CGSize(width: width, height: height))
                } else {
                    input.predictor.setDisplay(pointSize: nil)
                }
            } else {
                input.cursorLocal = false
            }
        }
        eventContinuation.yield(.state(newState))
    }

    private func finish(_ reason: SessionEndReason) -> SessionEndReason {
        endReason = reason
        setState(.ended(reason))
        eventContinuation.finish()
        frameContinuation.finish()
        statsContinuation.finish()
        agentStatsContinuation.finish()
        clipboardContinuation.finish()
        return reason
    }
}
