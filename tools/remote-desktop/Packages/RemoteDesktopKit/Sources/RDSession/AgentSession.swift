import Foundation
import RDInput
import RDMedia
import RDProtocol
import RDTransport

/// The agent's side of one viewer connection: answers the handshake, replies to pings, and drives
/// the video source. One instance per accepted `TransportConnection`.
///
/// Typical use, for each connection from the listener:
/// ```swift
/// let session = AgentSession(connection: connection, configuration: configuration, source: source)
/// Task { for await event in session.events { /* update menu */ } }
/// let reason = await session.run()     // returns when the viewer is gone
/// ```
public actor AgentSession {
    public struct Configuration: Sendable {
        public var agentName: String
        public var capabilities: Capabilities
        public var sessionID: String
        public var minVersion: UInt16
        public var maxVersion: UInt16
        /// How long a new connection has to open the control stream and say hello.
        public var handshakeTimeout: Duration
        /// After refusing a client, how long to wait for it to hang up before closing ourselves,
        /// so the refusal has time to arrive.
        public var rejectGrace: Duration
        /// With a key or button held and no ping from the viewer for this long, everything is
        /// released (pings come once a second). Covers a phone that vanished mid-press.
        public var inputWatchdogTimeout: Duration
        /// How often the input sink's `status` is checked for changes to tell the viewer about.
        public var inputStatusPollInterval: Duration
        /// How often `agentStats` is published while video is streaming.
        public var statsInterval: Duration = .seconds(1)
        /// Whether the session adapts the video bitrate, frame rate and resolution to the link
        /// (M4). `.fixed` leaves the source alone, as before.
        public var rateControl: RateControlPolicy = .fixed
        /// How often the clipboard's change count is checked while a viewer wants copies pushed (M7).
        public var clipboardPollInterval: Duration = .milliseconds(500)
        /// The most the agent accepts from a viewer's clipboard.
        public var clipboardLimits = ClipboardLimits()
        /// While video is streaming a clipboard transfer is written no faster than this share of
        /// the video bitrate, and no slower than `clipboardMinBitrate`. Without video it is not paced.
        public var clipboardVideoShare = 0.5
        public var clipboardMinBitrate = 1_000_000
        /// How long a clipboard transfer waits for the viewer's answer.
        public var clipboardAckTimeout: Duration = .seconds(10)

        public init(
            agentName: String, capabilities: Capabilities, sessionID: String = UUID().uuidString,
            minVersion: UInt16 = minSupportedProtocolVersion, maxVersion: UInt16 = protocolVersion,
            handshakeTimeout: Duration = .seconds(5), rejectGrace: Duration = .milliseconds(500),
            inputWatchdogTimeout: Duration = .seconds(3), inputStatusPollInterval: Duration = .milliseconds(250)
        ) {
            self.inputWatchdogTimeout = inputWatchdogTimeout
            self.inputStatusPollInterval = inputStatusPollInterval
            self.agentName = agentName
            self.capabilities = capabilities
            self.sessionID = sessionID
            self.minVersion = minVersion
            self.maxVersion = maxVersion
            self.handshakeTimeout = handshakeTimeout
            self.rejectGrace = rejectGrace
        }
    }

    public enum Event: Sendable, Equatable {
        /// The viewer passed the handshake.
        case established(Hello, version: UInt16)
        case videoStarted(VideoConfig)
        /// The video source could not start; the session stays up without video.
        case videoFailed(String)
        case stats(ClientStats)
        case ended(SessionEndReason)
    }

    /// Session events, in order. **Single consumer.** Finishes when the session ends.
    public nonisolated let events: AsyncStream<Event>

    /// What the agent's side of the video link is doing (M4): published every
    /// `Configuration.statsInterval` while video is streaming, for the menu and the log. Only the
    /// latest value is kept for a slow consumer. **Single consumer.** Finishes when the session ends.
    public nonisolated let agentStats: AsyncStream<AgentStats>

    /// Clipboard traffic (M7), for the menu: what went to the viewer, what came from it, what was
    /// held back. Types and sizes only. **Single consumer.** Finishes when the session ends.
    public nonisolated let clipboardEvents: AsyncStream<ClipboardEvent>

    /// The viewer's hello, once the handshake has succeeded.
    public private(set) var client: Hello?
    public private(set) var endReason: SessionEndReason?
    /// How long this session took to get going, from the start of `run()`.
    public private(set) var timeline = ConnectTimeline()
    /// The certificate fingerprint the viewer presented, if any.
    public nonisolated var peerFingerprintHex: String? { connection.peerFingerprint?.hex }

    private let connection: any TransportConnection
    private let configuration: Configuration
    private let source: (any VideoSource)?
    private let inputSink: (any InputSink)?
    private let inputReceiver: InputReceiver?
    private let isBusy: @Sendable () -> Bool
    private let now: @Sendable () -> UInt64
    private let eventContinuation: AsyncStream<Event>.Continuation
    private let agentStatsContinuation: AsyncStream<AgentStats>.Continuation
    private let clipboardContinuation: AsyncStream<ClipboardEvent>.Continuation
    private let clipboard: (any LocalClipboard)?
    /// Exists once a viewer that lists `"clipboard"` is accepted (and we have a clipboard).
    private var clipboardChannel: ClipboardChannel?
    private var clipboardEnabled = true
    private var runStartedAt: ContinuousClock.Instant?
    private var meter = VideoMeter()
    /// The gate of the running video start, and the counts of the gates before it: the totals
    /// in `AgentStats` cover the whole session.
    private var gate: FrameGate?
    private var earlierGates = FrameGate.Counters()
    private var statsTask: Task<Void, Never>?
    private var lastStatsAt: ContinuousClock.Instant?
    /// The viewer listed `"agentStats"`.
    private var wantsAgentStats = false

    /// Rate control, once the first stream has started under an adaptive policy.
    private struct RateState {
        var controller: RateController
        var startedAt: ContinuousClock.Instant
        /// The gate totals when the controller was last fed.
        var lastCounters: FrameGate.Counters
    }
    private var rate: RateState?
    /// The viewer's newest request after negotiation (codec, cursor), before the resolution step:
    /// what a restart for a new step starts from.
    private var clientRequest: StartVideo?
    /// What the running stream was started from, and what the source said about it.
    private var startedRequest: StartVideo?
    private var sourceMaxFps = 60
    private var fullPixelCount = 0
    private var streamCodec = VideoCodec.h264
    private var path = AgentStats.Path.unknown
    private var relayRegion: String?
    private var transportReport: TransportReport?
    /// From the viewer's stats: latency waits for the next sample, the rest is its last word.
    private var pendingClientLatencyMs: Double?
    private var clientRttMs: Double?
    private var clientNetwork: String?
    private var clientConstrained = false

    private var handshake: AgentHandshake
    private var control: FramedStream?
    private var started = false
    private var streamTasks: [Task<Void, Never>] = []
    private var timeoutTask: Task<Void, Never>?
    private var graceTask: Task<Void, Never>?
    private var videoTask: Task<Void, Never>?
    /// The newest `startVideo` not yet acted on. Starting capture is slow, so it runs on
    /// `startTask`, off the control loop, and requests that arrive meanwhile replace each other.
    private var pendingStart: StartVideo?
    private var startTask: Task<Void, Never>?
    /// A `stopVideo` arrived while a start was in flight.
    private var stopAfterStart = false
    /// Frame IDs count up from 0 for the whole session, across video restarts.
    private var nextFrameID: UInt32 = 0
    /// The viewer listed the `"input"` feature (and we have a sink), so it may open the input stream.
    private var inputNegotiated = false
    private var inputStreamAccepted = false
    private var lastInputStatus: InputStatus?
    private var inputStatusTask: Task<Void, Never>?

    /// - Parameters:
    ///   - source: Where video comes from. `nil` runs the control channel only.
    ///   - inputSink: Where the viewer's input is posted. `nil` makes the session view-only: the
    ///     `"input"` feature is not advertised and an input stream is ignored. With a sink, the
    ///     feature is advertised whatever `configuration.capabilities.features` says.
    ///   - cursorShapes: Which pointer the Mac shows, for a viewer that draws the pointer itself.
    ///     The `"cursor"` feature is advertised exactly when this and `inputSink` are given
    ///     (positions and shapes travel on the input stream), whatever the configuration says.
    ///   - clipboard: The Mac's pasteboard (M7). The `"clipboard"` feature is advertised exactly
    ///     when this is given, whatever the configuration says.
    ///   - isBusy: Asked when a hello arrives; return true to refuse with `busy` (single-viewer rule).
    ///   - now: The agent clock in microseconds, the same clock that stamps captured frames.
    public init(
        connection: any TransportConnection, configuration: Configuration, source: (any VideoSource)? = nil,
        inputSink: (any InputSink)? = nil, cursorShapes: (any CursorShapeSource)? = nil,
        clipboard: (any LocalClipboard)? = nil, isBusy: @escaping @Sendable () -> Bool = { false },
        now: @escaping @Sendable () -> UInt64 = { MediaTimestamp.hostNow.microseconds }
    ) {
        self.connection = connection
        self.configuration = configuration
        self.source = source
        self.inputSink = inputSink
        inputReceiver = inputSink.map {
            InputReceiver(sink: $0, cursorShapes: cursorShapes, watchdogTimeout: configuration.inputWatchdogTimeout)
        }
        self.isBusy = isBusy
        self.now = now
        self.clipboard = clipboard
        var capabilities = configuration.capabilities
        capabilities.features.removeAll { $0 == Capabilities.clipboardFeature }
        if clipboard != nil { capabilities.features.append(Capabilities.clipboardFeature) }
        capabilities.features.removeAll { $0 == Capabilities.inputFeature }
        if inputSink != nil { capabilities.features.append(Capabilities.inputFeature) }
        capabilities.features.removeAll { $0 == Capabilities.cursorFeature }
        if inputSink != nil, cursorShapes != nil { capabilities.features.append(Capabilities.cursorFeature) }
        // `stopVideo` is handled here, whatever the source is.
        capabilities.features.removeAll { $0 == Capabilities.stopVideoFeature }
        capabilities.features.append(Capabilities.stopVideoFeature)
        handshake = AgentHandshake(
            configuration: .init(
                minVersion: configuration.minVersion, maxVersion: configuration.maxVersion,
                agentName: configuration.agentName, capabilities: capabilities,
                sessionID: configuration.sessionID))
        (events, eventContinuation) = AsyncStream.makeStream()
        (agentStats, agentStatsContinuation) = AsyncStream.makeStream(bufferingPolicy: .bufferingNewest(1))
        (clipboardEvents, clipboardContinuation) = AsyncStream.makeStream(bufferingPolicy: .bufferingNewest(16))
    }

    /// Serves the connection until it ends. Call once.
    public func run() async -> SessionEndReason {
        guard !started else { return endReason ?? .stopped }
        started = true
        runStartedAt = .now
        timeline.connectedMs = 0
        if endReason == nil {
            armHelloTimeout()
            do {
                for try await stream in connection.inboundStreams {
                    // Each stream gets its own task, so a silent stream can't hold up the others.
                    streamTasks.append(Task { await self.accept(stream) })
                    if endReason != nil { break }
                }
            } catch {
                // The connection ended; the reason, if any, is already recorded.
            }
        }

        timeoutTask?.cancel()
        graceTask?.cancel()
        inputStatusTask?.cancel()
        statsTask?.cancel()
        await clipboardChannel?.close()
        await connection.close(.normal)
        // Closing ends every stream, so these finish promptly. Waiting (rather than cancelling)
        // lets the control stream process a goodbye that was already received.
        for task in streamTasks { await task.value }
        // The input stream released everything when it ended; this covers a session that never had one.
        inputReceiver?.releaseAll()
        videoTask?.cancel()
        // Not awaited: a start that is still waiting on the system must not hold the session open.
        // If it finishes later it sees the session is over and stops the source again.
        startTask?.cancel()
        await source?.stop()
        // The connection is closed and the source has finished its stream, so this ends promptly.
        await videoTask?.value
        let reason = endReason ?? .connectionLost
        endReason = reason
        eventContinuation.yield(.ended(reason))
        eventContinuation.finish()
        agentStatsContinuation.finish()
        clipboardContinuation.finish()
        return reason
    }

    /// The agent's own switch for clipboard sharing (M7), on by default. Off: the pasteboard is
    /// neither read nor written for this viewer, and it is told `clipboardStatus` `"off"`.
    public func setClipboardEnabled(_ enabled: Bool) async {
        clipboardEnabled = enabled
        await clipboardChannel?.setEnabled(enabled)
    }

    /// True once a viewer that shares clipboards is connected.
    public var isClipboardNegotiated: Bool { clipboardChannel != nil }

    /// How many input events have been injected so far. For logs: counts only, never the events.
    public nonisolated var inputEventsApplied: UInt64 { inputReceiver?.appliedCount ?? 0 }

    /// Reads the input sink's `status` now and tells the viewer if it changed. The session also
    /// does this by itself every `Configuration.inputStatusPollInterval`; call this to skip the wait
    /// (right after the user grants Accessibility or flips "Allow control", say).
    public func refreshInputStatus() async {
        guard inputNegotiated, endReason == nil, let inputSink else { return }
        let status = inputSink.status
        guard status != lastInputStatus else { return }
        lastInputStatus = status
        // Nothing may stay held on a Mac the viewer can no longer control.
        if !status.enabled { inputReceiver?.releaseAll() }
        try? await control?.send(.inputStatus(status))
    }

    /// Ends the session, telling the viewer why. `run()` returns `.stopped`.
    ///
    /// For a revoked device: `stop(reason: Bye.revoked, code: .unauthorized)`. The viewer then ends
    /// with `.notPaired`. The close is not delayed for the goodbye to arrive: a revoked device
    /// gets no extra time on the connection. If the goodbye is lost the viewer sees a dropped
    /// connection, and `.notPaired` on its next attempt.
    public func stop(reason: String = "stopped", code: CloseCode = .normal) async {
        // The goodbye goes out before the session is marked as over. Marked first, the control
        // loop would see that on its next message (a ping, say) and close the connection while
        // the goodbye is still on its way out.
        if endReason == nil, let control {
            try? await control.send(.bye(Bye(reason: reason)))
        }
        if endReason == nil { endReason = .stopped }
        await connection.close(code)
    }

    // MARK: Streams

    private func accept(_ stream: any TransportStream) async {
        guard let kindByte = try? await stream.readKindByte() else { return }
        switch StreamKind(rawValue: kindByte) {
        case .control where control == nil:
            let framed = FramedStream(stream)
            control = framed
            do {
                for try await message in framed.controlMessages() {
                    await handle(message)
                    if endReason != nil, graceTask == nil { break }
                }
            } catch {
                // A malformed message or a dropped stream both end the session.
            }
            // The control stream is the session: when it is over, so is everything else.
            graceTask?.cancel()
            if endReason == nil { endReason = .connectionLost }
            await connection.close(.normal)
        case .control:
            await fail(Reject(code: .protocolError, message: "second control stream"))
        case .input where inputNegotiated && !inputStreamAccepted && endReason == nil:
            // One input stream per session, and only once the viewer is accepted. The receiver
            // runs on this task, outside the actor.
            inputStreamAccepted = true
            await inputReceiver?.serve(stream)
        case .clipboard where clipboardChannel != nil && endReason == nil:
            await clipboardChannel?.serve(stream)
        default:
            // A kind this build doesn't serve or doesn't know, or an input stream that came too
            // early or twice: drain and ignore, never fail the connection.
            while let chunk = try? await stream.receive(atMost: 64 * 1024), !chunk.endOfStream {}
        }
    }

    // MARK: Messages

    private func handle(_ message: ControlMessage) async {
        switch message {
        case .ping(let ping):
            inputReceiver?.notePing()
            try? await control?.send(.pong(Pong(id: ping.id, sentAt: ping.sentAt, receivedAt: now())))
        case .pong:
            break
        case .bye(let bye):
            if endReason == nil { endReason = .peerSaidBye(bye.reason) }
        default:
            await perform(handshake.receive(message, busy: isBusy()))
            guard let clipboardChannel, endReason == nil else { break }
            switch message {
            case .clipboardPolicy(let policy): await clipboardChannel.setPolicy(policy)
            case .clipboardRequest(let request): await clipboardChannel.handle(request)
            case .clipboardAck(let ack): await clipboardChannel.handle(ack)
            default: break
            }
        }
    }

    /// How fast a clipboard transfer may be written right now, in bytes per second.
    private func clipboardPace() -> Int? {
        guard case .streaming(_, let config) = handshake.state else { return nil }
        let video = rate?.controller.rate.bitrate ?? config.bitrate
        return max(configuration.clipboardMinBitrate, Int(Double(video) * configuration.clipboardVideoShare)) / 8
    }

    private func sendControl(_ message: ControlMessage) async {
        guard endReason == nil else { return }
        try? await control?.send(message)
    }

    private func perform(_ actions: [AgentHandshake.Action]) async {
        // Decided before the ack is sent (the first suspension below): the viewer opens its input
        // stream as soon as it reads the ack, and that stream can reach `accept` before this
        // method gets as far as `.established`.
        for case .established(let hello, _) in actions
        where inputSink != nil && hello.capabilities.features.contains(Capabilities.inputFeature) {
            inputNegotiated = true
            inputReceiver?.setSendsShapes(hello.capabilities.features.contains(Capabilities.cursorFeature))
        }
        for case .established(let hello, _) in actions {
            // Also before the ack goes out: a pipelined `startVideo` is negotiated against this hello.
            client = hello
            wantsAgentStats = hello.capabilities.features.contains(Capabilities.agentStatsFeature)
            // The channel exists before the ack goes out, so the viewer's first clipboard stream finds it.
            if let clipboard, hello.capabilities.features.contains(Capabilities.clipboardFeature) {
                var channel = ClipboardChannel.Configuration()
                channel.receiveLimits = configuration.clipboardLimits
                channel.pollInterval = configuration.clipboardPollInterval
                channel.ackTimeout = configuration.clipboardAckTimeout
                clipboardChannel = ClipboardChannel(
                    connection: connection, clipboard: clipboard, configuration: channel, events: clipboardContinuation,
                    pace: { [weak self] in await self?.clipboardPace() },
                    sendControl: { [weak self] in await self?.sendControl($0) })
            }
        }
        for action in actions {
            switch action {
            case .send(let message):
                try? await control?.send(message)
            case .established(let hello, let version):
                timeoutTask?.cancel()
                mark(\.establishedMs)
                client = hello
                eventContinuation.yield(.established(hello, version: version))
                if inputNegotiated {
                    await refreshInputStatus()
                    startInputStatusPolling()
                }
                if let clipboardChannel {
                    if !clipboardEnabled { await clipboardChannel.setEnabled(false) }
                    await clipboardChannel.startWatching()
                }
            case .startVideo(let request):
                scheduleStart(request)
            case .forceKeyframe(let request):
                keyframeExpected()
                await source?.requestKeyframe(request)
            case .stats(let stats):
                eventContinuation.yield(.stats(stats))
                await note(stats)
            case .stopVideo:
                await stopVideo()
            case .fail(let reject):
                await fail(reject, alreadySent: true)
            }
        }
    }

    /// Starting capture can take hundreds of milliseconds (it waits on ScreenCaptureKit). Doing
    /// that inside the control loop would delay every pong behind it and inflate the viewer's
    /// first round-trip measurements, so it runs on its own task.
    private func scheduleStart(_ request: StartVideo) {
        pendingStart = request
        // The newest word wins: a stop that came before this request no longer applies.
        stopAfterStart = false
        guard startTask == nil else { return }
        startTask = Task { await self.runStarts() }
    }

    private func runStarts() async {
        while endReason == nil {
            if let request = pendingStart {
                pendingStart = nil
                await startVideo(request)
            } else if stopAfterStart {
                // A `stopVideo` arrived while this task had a start in flight, or before it got to run.
                stopAfterStart = false
                videoTask?.cancel()
                inputReceiver?.videoStopped()
                await source?.stop()
            } else {
                break
            }
        }
        startTask = nil
    }

    /// The viewer sent `stopVideo`: the source stops, the session stays.
    private func stopVideo() async {
        pendingStart = nil
        guard startTask == nil else {
            // Never stop a source in the middle of its start: `runStarts` does it right after.
            stopAfterStart = true
            return
        }
        videoTask?.cancel()
        inputReceiver?.videoStopped()
        await source?.stop()
    }

    private func startVideo(_ request: StartVideo) async {
        guard let source else {
            let failure = VideoFailed(code: .noSource, message: "this agent has no video source")
            await perform(handshake.videoFailed(failure))
            eventContinuation.yield(.videoFailed(failure.message))
            return
        }
        let policy = configuration.rateControl
        let negotiated = negotiate(request)
        clientRequest = negotiated
        // What the source is asked for: the viewer's box times the resolution step, and the
        // bitrate rate control is at (or will start at).
        var effective = negotiated
        let scale = policy.isAdaptive ? rate?.controller.rate.scale ?? 1 : 1
        if policy.isAdaptive {
            effective.maxWidth = Self.scaled(negotiated.maxWidth, by: scale)
            effective.maxHeight = Self.scaled(negotiated.maxHeight, by: scale)
            effective.maxBitrate = rate?.controller.rate.bitrate ?? firstBitrate(for: negotiated)
        }
        do {
            let gate = FrameGate()
            var video = try await source.start(effective, gate: gate)
            guard endReason == nil else {
                // The session ended while capture was starting; `run()` has already stopped the source once.
                await source.stop()
                return
            }
            if policy.isAdaptive {
                // Size the limits for this stream and put the source at the controller's rate.
                // The configuration the viewer gets says what the stream really starts at.
                let target = adoptStream(video.config, from: negotiated, scale: scale)
                if target.bitrate != video.config.bitrate || target.fps != video.config.fps {
                    await source.setRate(bitrate: target.bitrate, fps: target.fps)
                }
                video.config.bitrate = target.bitrate
                video.config.fps = target.fps
                guard endReason == nil else {
                    await source.stop()
                    return
                }
                // The new limits moved the resolution step (rare): start once more at that size.
                if target.scale != scale, pendingStart == nil, !stopAfterStart { pendingStart = negotiated }
            }
            // The viewer sent `stopVideo` while capture was starting; `runStarts` stops the source.
            if case .ready = handshake.state { return }
            // The configuration goes out before the first frame it describes.
            inputReceiver?.setVideo(
                displayID: video.config.displayID, epoch: video.config.epoch,
                cursorLocal: video.config.cursor == StartVideo.cursorLocal)
            if let old = self.gate { earlierGates.add(old.counters) }
            self.gate = gate
            await perform(handshake.videoStarted(video.config))
            mark(\.configuredMs)
            eventContinuation.yield(.videoStarted(video.config))
            startStatsLoop()
            let previous = videoTask
            previous?.cancel()
            let stream = video
            videoTask = Task {
                // Never two senders at once: frame IDs must go out in order.
                await previous?.value
                await self.sendFrames(of: stream, gate: gate)
            }
        } catch {
            let failure =
                (error as? any VideoFailureConvertible)?.videoFailure
                ?? VideoFailed(code: .other, message: String(describing: error))
            await perform(handshake.videoFailed(failure))
            eventContinuation.yield(.videoFailed(failure.message))
        }
    }

    /// Settles what the two sides can do, so the source does not have to look at capabilities:
    /// the codec both support, and the pointer drawn by the viewer only if both sides can.
    private func negotiate(_ request: StartVideo) -> StartVideo {
        var request = request
        let agent = handshake.configuration.capabilities
        request.codec = negotiateCodec(
            requested: request.codec, client: client?.capabilities.videoCodecs ?? [], agent: agent.videoCodecs)
        // The viewer needs the input stream too: that is where positions and shapes arrive.
        let bothDrawCursors =
            inputNegotiated && agent.features.contains(Capabilities.cursorFeature)
            && client?.capabilities.features.contains(Capabilities.cursorFeature) == true
        // `nil` is "in the video", as for every request before M4.
        request.cursor = request.cursor == StartVideo.cursorLocal && bothDrawCursors ? StartVideo.cursorLocal : nil
        return request
    }

    private static func scaled(_ length: Int, by scale: Double) -> Int {
        guard scale != 1 else { return length }
        // Even, as encoders want.
        return max(Int((Double(length) * scale / 2).rounded()) * 2, 2)
    }

    /// Sends each frame on its own unidirectional stream: kind byte, header, parameter sets,
    /// payload, FIN. Frames are sent one after another, so a slow network backs up into the gate
    /// and the source skips captures instead of queueing them.
    private func sendFrames(of video: VideoStream, gate: FrameGate) async {
        // Frames are taken from the source as they leave the encoder and given their time there,
        // whatever the sender below is waiting on. Without this a frame that queued behind a slow
        // send would look as if it had only just been encoded.
        let (ready, readyContinuation) = AsyncStream<(EncodedFrame, ContinuousClock.Instant)>.makeStream()
        let pump = Task {
            for await frame in video.frames { readyContinuation.yield((frame, .now)) }
            readyContinuation.finish()
        }
        defer { pump.cancel() }
        for await (var frame, readyAt) in ready {
            defer { gate.leave() }
            if Task.isCancelled || endReason != nil { break }
            frame.streamID = video.config.streamID
            frame.epoch = video.config.epoch
            frame.frameID = nextFrameID
            guard let encoded = try? VideoFrameCoding.encode(frame), encoded.count <= VideoFrameCoding.maxFrameSize
            else {
                // Unsendable (absurdly large). Later frames depend on it, so start over.
                await source?.requestKeyframe(RequestKeyframe(streamID: video.config.streamID, reason: .gap))
                continue
            }
            nextFrameID &+= 1
            meter.sending(readyAt: readyAt)
            do {
                let stream = try await connection.openStream(.unidirectional)
                try await stream.send(Data([StreamKind.video.rawValue]) + encoded, endOfStream: true)
            } catch {
                meter.sent(bytes: 0, readyAt: readyAt, now: .now)
                // The connection is going away; `run()` notices on its own.
                break
            }
            meter.sent(bytes: encoded.count + 1, readyAt: readyAt, now: .now)
            mark(\.firstFrameMs)
        }
    }

    // MARK: Measurement

    /// Records the first time a point of the timeline is reached.
    private func mark(_ point: WritableKeyPath<ConnectTimeline, Double?>) {
        guard timeline[keyPath: point] == nil, let runStartedAt else { return }
        timeline[keyPath: point] = (ContinuousClock.now - runStartedAt).milliseconds
    }

    /// One timer for rate control (every `RateControlPolicy.interval`) and the stats (every
    /// `Configuration.statsInterval`).
    private func startStatsLoop() {
        guard statsTask == nil else { return }
        let policy = configuration.rateControl
        let interval = policy.isAdaptive ? min(policy.interval, configuration.statsInterval) : configuration.statsInterval
        statsTask = Task { [weak self] in
            while !Task.isCancelled {
                do { try await Task.sleep(for: interval) } catch { return }
                await self?.tick()
            }
        }
    }

    private func tick() async {
        guard endReason == nil, case .streaming = handshake.state else { return }
        await feedRateController()
        let now = ContinuousClock.now
        if let lastStatsAt, now - lastStatsAt < configuration.statsInterval { return }
        lastStatsAt = now
        // Once a second is as often as the transport is asked. A transport that measures nothing
        // leaves what `setTransportReport` was given.
        if let report = await connection.report() { transportReport = report }
        await publishStats()
    }

    private func publishStats() async {
        guard endReason == nil, case .streaming(_, let config) = handshake.state else { return }
        let second = meter.lastSecond(now: .now)
        let counters = gateTotals
        let target = rate?.controller.rate ?? VideoRate(bitrate: config.bitrate, fps: config.fps)
        let stats = AgentStats(
            targetBitrate: target.bitrate, sentBitrate: second.bitrate, encodedFps: second.fps, targetFps: target.fps,
            framesSkipped: counters.refused, framesDroppedByEncoder: counters.abandoned,
            sendDelayMs: second.worstDelayMs, scale: target.scale, path: path, relayRegion: relayRegion,
            state: rate?.controller.state.rawValue ?? "fixed", transportRttMs: transportReport?.smoothedRttMs,
            retransmitPercent: transportReport?.retransmitFraction.map { $0 * 100 }, reason: rate?.controller.lastReason)
        agentStatsContinuation.yield(stats)
        if wantsAgentStats { try? await control?.send(.agentStats(stats)) }
    }

    private var gateTotals: FrameGate.Counters {
        var counters = earlierGates
        if let gate { counters.add(gate.counters) }
        return counters
    }

    // MARK: Rate control

    /// Tells the session how the viewer reaches this Mac, from the app's Tailscale poll. Shown in
    /// `agentStats`; a relayed path also lowers the bitrate ceiling and the frame rate.
    public func setPath(_ path: AgentStats.Path, relayRegion: String? = nil) async {
        guard path != self.path || relayRegion != self.relayRegion else { return }
        self.path = path
        self.relayRegion = relayRegion
        await limitsChanged()
    }

    /// For a transport that cannot answer `TransportConnection.report()` itself: what is known
    /// about the connection from elsewhere. The session asks its connection once a second, and
    /// an answer from there replaces this.
    public func setTransportReport(rttMs: Double?, retransmitFraction: Double?) {
        transportReport = TransportReport(smoothedRttMs: rttMs, retransmitFraction: retransmitFraction)
    }

    /// The rate the session last asked the source for, once adaptive rate control is running.
    public var videoRate: VideoRate? { rate?.controller.rate }

    /// Where the first stream starts, before there is a controller: the policy's start value
    /// under every ceiling that is already known.
    private func firstBitrate(for request: StartVideo) -> Int {
        let policy = configuration.rateControl
        let ceilings = [policy.maxBitrate, request.maxBitrate] + pathCeilings(for: request)
        let start = policy.startBitrate ?? RateController.Limits.firstConnectBitrate
        return max(ceilings.compactMap { $0 }.reduce(start, min), 1)
    }

    private func pathCeilings(for request: StartVideo?) -> [Int?] {
        let policy = configuration.rateControl
        return [
            path == .relay ? policy.relayMaxBitrate : nil,
            clientConstrained ? policy.constrainedMaxBitrate : nil,
            // The viewer's own ceiling, when it sends one, is its answer for cellular.
            clientNetwork == "cellular" && request?.maxBitrate == nil ? policy.cellularMaxBitrate : nil,
        ]
    }

    private func limits() -> RateController.Limits {
        let policy = configuration.rateControl
        var maxFps = sourceMaxFps
        // Above 5 megapixels the encoder cannot keep 60 fps; a relay or Low Data Mode should not try.
        if fullPixelCount > 5_000_000 || path == .relay || clientConstrained { maxFps = min(maxFps, 30) }
        // The quality ceiling: more bits than this buy nothing visible at this size.
        let quality = VideoEncoder.Configuration.defaultBitrate(codec: streamCodec, width: fullPixelCount, height: 1, fps: maxFps)
        let ceilings = [policy.maxBitrate, clientRequest?.maxBitrate] + pathCeilings(for: clientRequest)
        return RateController.Limits(
            minBitrate: policy.minBitrate, maxBitrate: ceilings.compactMap { $0 }.reduce(quality, min),
            startBitrate: policy.startBitrate, maxFps: maxFps,
            allowsScaleSteps: wantsAgentStats || policy.scaleStepsForLegacyClients, pixelCount: fullPixelCount)
    }

    /// A stream has started: sizes the limits for it and creates the controller, or tells the
    /// one there is.
    /// - Returns: The rate the stream should run at.
    private func adoptStream(_ config: VideoConfig, from request: StartVideo, scale: Double) -> VideoRate {
        sourceMaxFps = max(config.fps, 1)
        streamCodec = VideoCodec(rawValue: config.codec) ?? .h264
        // A restart of the same request for a resolution step keeps the size it was measured at
        // full scale; rounding must not make it look like another stream.
        if request != startedRequest || scale == 1 || fullPixelCount == 0 {
            fullPixelCount = max(Int((Double(config.width * config.height) / (scale * scale)).rounded()), 1)
        }
        startedRequest = request
        let now = ContinuousClock.now
        if var state = rate {
            _ = state.controller.setLimits(limits())
            state.controller.keyframeExpected(at: now - state.startedAt)
            rate = state
        } else {
            rate = RateState(
                controller: RateController(limits: limits(), tuning: configuration.rateControl.tuning), startedAt: now,
                lastCounters: gateTotals)
        }
        return rate?.controller.rate ?? VideoRate(bitrate: config.bitrate, fps: config.fps)
    }

    private func feedRateController() async {
        // Not while a start is in flight: its keyframe and its new gate belong to the next stream.
        guard var state = rate, startTask == nil else { return }
        let now = ContinuousClock.now
        let interval = meter.takeInterval(now: now)
        let totals = gateTotals
        let last = state.lastCounters
        let refused = Int(totals.refused &- last.refused)
        let sample = RateController.Sample(
            time: now - state.startedAt, sentBytes: interval.bytes,
            framesOffered: Int(totals.entered &- last.entered) + refused, framesRefused: refused,
            framesDroppedByEncoder: Int(totals.abandoned &- last.abandoned), sendDelayMs: interval.worstDelayMs,
            clientLatencyMs: pendingClientLatencyMs, rttMs: clientRttMs ?? transportReport?.smoothedRttMs,
            retransmitFraction: transportReport?.retransmitFraction)
        pendingClientLatencyMs = nil
        let before = state.controller.rate
        let change = state.controller.update(sample)
        state.lastCounters = totals
        rate = state
        if let change { await apply(change, from: before) }
    }

    /// The ceilings moved (path, the viewer's network): the controller clamps at once.
    private func limitsChanged() async {
        guard var state = rate else { return }
        let before = state.controller.rate
        let change = state.controller.setLimits(limits())
        rate = state
        if let change { await apply(change, from: before) }
    }

    private func apply(_ new: VideoRate, from old: VideoRate) async {
        guard endReason == nil, case .streaming = handshake.state else { return }
        if new.scale != old.scale, let clientRequest {
            // A resolution step is a restart: new epoch, new `videoConfig`, keyframe. The start
            // itself passes the bitrate and frame rate on.
            scheduleStart(clientRequest)
        } else if new.bitrate != old.bitrate || new.fps != old.fps {
            await source?.setRate(bitrate: new.bitrate, fps: new.fps)
        }
    }

    private func keyframeExpected() {
        guard var state = rate else { return }
        state.controller.keyframeExpected(at: ContinuousClock.now - state.startedAt)
        rate = state
    }

    /// The viewer's stats: its latency feeds the next sample, its network sets ceilings.
    private func note(_ stats: ClientStats) async {
        if stats.latencyMs > 0 { pendingClientLatencyMs = stats.latencyMs }
        if stats.rttMs > 0 { clientRttMs = stats.rttMs }
        let constrained = stats.constrained ?? false
        guard stats.network != clientNetwork || constrained != clientConstrained else { return }
        clientNetwork = stats.network
        clientConstrained = constrained
        await limitsChanged()
    }

    /// Records the failure and closes: immediately for a timeout, otherwise after a short grace
    /// so the reject message can reach the viewer first.
    private func fail(_ reject: Reject, alreadySent: Bool = false) async {
        if endReason == nil {
            endReason = reject.code == .timeout ? .timedOut : .rejected(reject)
        }
        if reject.code == .timeout {
            await connection.close(.normal)
            return
        }
        if !alreadySent {
            try? await control?.send(.reject(reject))
        }
        guard graceTask == nil else { return }
        let grace = configuration.rejectGrace
        let connection = connection
        let code = Self.closeCode(for: reject.code)
        graceTask = Task {
            do { try await Task.sleep(for: grace) } catch { return }
            await connection.close(code)
        }
    }

    private static func closeCode(for code: Reject.Code) -> CloseCode {
        switch code {
        case .versionMismatch: .versionMismatch
        case .busy: .busy
        case .unauthorized: .unauthorized
        default: .protocolError
        }
    }

    // MARK: Timers

    private func armHelloTimeout() {
        let timeout = configuration.handshakeTimeout
        timeoutTask = Task { [weak self] in
            do { try await Task.sleep(for: timeout) } catch { return }
            await self?.helloTimeoutFired()
        }
    }

    private func startInputStatusPolling() {
        guard inputStatusTask == nil else { return }
        let interval = configuration.inputStatusPollInterval
        inputStatusTask = Task { [weak self] in
            while !Task.isCancelled {
                do { try await Task.sleep(for: interval) } catch { return }
                await self?.refreshInputStatus()
            }
        }
    }

    private func helloTimeoutFired() async {
        guard !Task.isCancelled else { return }
        await perform(handshake.timedOut())
    }
}

extension FrameGate.Counters {
    mutating func add(_ other: FrameGate.Counters) {
        entered += other.entered
        refused += other.refused
        abandoned += other.abandoned
    }
}
