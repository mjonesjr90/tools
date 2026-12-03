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
    private var runStartedAt: ContinuousClock.Instant?
    private var meter = VideoMeter()
    /// The gate of the running video start, and the counts of the gates before it: the totals
    /// in `AgentStats` cover the whole session.
    private var gate: FrameGate?
    private var earlierGates = FrameGate.Counters()
    private var statsTask: Task<Void, Never>?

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
    ///   - isBusy: Asked when a hello arrives; return true to refuse with `busy` (single-viewer rule).
    ///   - now: The agent clock in microseconds, the same clock that stamps captured frames.
    public init(
        connection: any TransportConnection, configuration: Configuration, source: (any VideoSource)? = nil,
        inputSink: (any InputSink)? = nil,
        isBusy: @escaping @Sendable () -> Bool = { false },
        now: @escaping @Sendable () -> UInt64 = { MediaTimestamp.hostNow.microseconds }
    ) {
        self.connection = connection
        self.configuration = configuration
        self.source = source
        self.inputSink = inputSink
        inputReceiver = inputSink.map { InputReceiver(sink: $0, watchdogTimeout: configuration.inputWatchdogTimeout) }
        self.isBusy = isBusy
        self.now = now
        var capabilities = configuration.capabilities
        capabilities.features.removeAll { $0 == Capabilities.inputFeature }
        if inputSink != nil { capabilities.features.append(Capabilities.inputFeature) }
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
        return reason
    }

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
        }
    }

    private func perform(_ actions: [AgentHandshake.Action]) async {
        // Decided before the ack is sent (the first suspension below): the viewer opens its input
        // stream as soon as it reads the ack, and that stream can reach `accept` before this
        // method gets as far as `.established`.
        for case .established(let hello, _) in actions
        where inputSink != nil && hello.capabilities.features.contains(Capabilities.inputFeature) {
            inputNegotiated = true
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
            case .startVideo(let request):
                scheduleStart(request)
            case .forceKeyframe(let request):
                await source?.requestKeyframe(request)
            case .stats(let stats):
                eventContinuation.yield(.stats(stats))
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
        guard startTask == nil else { return }
        startTask = Task { await self.runStarts() }
    }

    private func runStarts() async {
        while let request = pendingStart, endReason == nil {
            pendingStart = nil
            await startVideo(request)
            if stopAfterStart {
                stopAfterStart = false
                // Unless the viewer has asked again since: then the next round reconfigures.
                if pendingStart == nil, endReason == nil {
                    videoTask?.cancel()
                    await source?.stop()
                }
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
        await source?.stop()
    }

    private func startVideo(_ request: StartVideo) async {
        guard let source else {
            let failure = VideoFailed(code: .noSource, message: "this agent has no video source")
            await perform(handshake.videoFailed(failure))
            eventContinuation.yield(.videoFailed(failure.message))
            return
        }
        do {
            let gate = FrameGate()
            let video = try await source.start(request, gate: gate)
            guard endReason == nil else {
                // The session ended while capture was starting; `run()` has already stopped the source once.
                await source.stop()
                return
            }
            // The viewer sent `stopVideo` while capture was starting; `runStarts` stops the source.
            if case .ready = handshake.state { return }
            // The configuration goes out before the first frame it describes.
            inputReceiver?.setVideo(displayID: video.config.displayID, epoch: video.config.epoch)
            if let old = self.gate { earlierGates.add(old.counters) }
            self.gate = gate
            await perform(handshake.videoStarted(video.config))
            mark(\.configuredMs)
            eventContinuation.yield(.videoStarted(video.config))
            startStatsLoop()
            let previous = videoTask
            previous?.cancel()
            videoTask = Task {
                // Never two senders at once: frame IDs must go out in order.
                await previous?.value
                await self.sendFrames(of: video, gate: gate)
            }
        } catch {
            let failure =
                (error as? any VideoFailureConvertible)?.videoFailure
                ?? VideoFailed(code: .other, message: String(describing: error))
            await perform(handshake.videoFailed(failure))
            eventContinuation.yield(.videoFailed(failure.message))
        }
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

    private func startStatsLoop() {
        guard statsTask == nil else { return }
        let interval = configuration.statsInterval
        statsTask = Task { [weak self] in
            while !Task.isCancelled {
                do { try await Task.sleep(for: interval) } catch { return }
                await self?.publishStats()
            }
        }
    }

    private func publishStats() {
        guard endReason == nil, case .streaming(_, let config) = handshake.state else { return }
        let second = meter.lastSecond(now: .now)
        var counters = earlierGates
        if let gate { counters.add(gate.counters) }
        agentStatsContinuation.yield(
            AgentStats(
                targetBitrate: config.bitrate, sentBitrate: second.bitrate, encodedFps: second.fps, targetFps: config.fps,
                framesSkipped: counters.refused, framesDroppedByEncoder: counters.abandoned,
                sendDelayMs: second.worstDelayMs, scale: 1, path: .unknown, state: "fixed"))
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
