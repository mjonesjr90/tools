/// The handshake state machines. They are pure values with no I/O and no clock: the session feeds
/// them the control messages it receives and performs the actions they return. Timeouts are the
/// session's job; it calls `timedOut()` when one fires.
///
/// `ping`, `pong` and `bye` are transport-level housekeeping that the session handles itself, so
/// both machines accept them in any state and return no actions.

/// Picks the protocol version for a session, or `nil` if the two ranges don't overlap.
public func negotiateVersion(
    localMin: UInt16, localMax: UInt16, remoteMin: UInt16, remoteMax: UInt16
) -> UInt16? {
    guard localMin <= localMax, remoteMin <= remoteMax else { return nil }
    let chosen = min(localMax, remoteMax)
    return chosen >= max(localMin, remoteMin) ? chosen : nil
}

// MARK: - Client

public struct ClientHandshake: Sendable {
    public enum State: Sendable, Equatable {
        case idle
        case awaitingAck
        /// Connected, no video requested (yet).
        case ready(HelloAck)
        case awaitingConfig(HelloAck)
        case streaming(HelloAck, VideoConfig)
        case failed(Reject.Code)
    }

    public enum Action: Sendable, Equatable {
        case send(ControlMessage)
        /// The agent accepted the session.
        case established(HelloAck)
        /// The agent announced a (new) video configuration.
        case configured(VideoConfig)
        /// The agent could not start video. The session is back to `ready`; ask again with `requestVideo`.
        case videoFailed(VideoFailed)
        /// The handshake failed; close the connection.
        case fail(Reject)
    }

    public private(set) var state: State = .idle
    private var hello: Hello?
    private var pendingRequest: StartVideo?
    /// `startVideo` went out together with `hello`; the ack moves straight on to waiting for the configuration.
    private var requestPipelined = false
    /// `stopVideo` was sent: a `videoConfig` that was already on its way may still arrive in `ready`.
    private var videoStopped = false

    public init() {}

    /// Begins the handshake. If `request` is given, video is requested too.
    ///
    /// - Parameter pipelined: Send `startVideo` right behind `hello` instead of waiting for the
    ///   ack, which saves a round trip. The control stream is ordered, so every agent since M1
    ///   handles the request after the hello, and ignores it if it refused the hello. `false`
    ///   keeps the M3 order.
    public mutating func start(hello: Hello, request: StartVideo? = nil, pipelined: Bool = true) -> [Action] {
        guard case .idle = state else { return [] }
        self.hello = hello
        state = .awaitingAck
        if let request, pipelined {
            requestPipelined = true
            return [.send(.hello(hello)), .send(.startVideo(request))]
        }
        pendingRequest = request
        return [.send(.hello(hello))]
    }

    /// Requests video, or changes the request, once the session is established.
    public mutating func requestVideo(_ request: StartVideo) -> [Action] {
        switch state {
        case .ready(let ack):
            videoStopped = false
            state = .awaitingConfig(ack)
            return [.send(.startVideo(request))]
        case .awaitingConfig, .streaming:
            return [.send(.startVideo(request))]
        case .idle, .awaitingAck:
            pendingRequest = request
            return []
        case .failed:
            return []
        }
    }

    /// Stops video on an established session, keeping the connection (M4). The session goes back
    /// to `ready`; `requestVideo` resumes. Does nothing unless video is running or starting, and
    /// nothing against an agent that does not list the `"stopVideo"` feature.
    public mutating func stopVideo() -> [Action] {
        let ack: HelloAck
        var streamID: UInt8 = 1
        switch state {
        case .awaitingConfig(let current): ack = current
        case .streaming(let current, let config): (ack, streamID) = (current, config.streamID)
        case .idle, .awaitingAck, .ready, .failed: return []
        }
        guard ack.capabilities.features.contains(Capabilities.stopVideoFeature) else { return [] }
        videoStopped = true
        state = .ready(ack)
        return [.send(.stopVideo(StopVideo(streamID: streamID)))]
    }

    public mutating func receive(_ message: ControlMessage) -> [Action] {
        if case .failed = state { return [] }
        switch message {
        case .ping, .pong, .bye, .unknown, .inputStatus, .agentStats, .clipboardStatus, .clipboardAck:
            // `inputStatus`, `agentStats` and the clipboard messages are not part of the handshake;
            // the session handles them.
            return []

        case .reject(let reject):
            state = .failed(reject.code)
            return [.fail(reject)]

        case .helloAck(let ack):
            guard case .awaitingAck = state, let hello else {
                return fail(.protocolError, "unexpected helloAck")
            }
            guard ack.version >= hello.minVersion, ack.version <= hello.maxVersion else {
                return fail(.versionMismatch, "agent chose version \(ack.version)")
            }
            var actions: [Action] = [.established(ack)]
            if let request = pendingRequest {
                // Asked for (or changed) while waiting for the ack: the newest request wins.
                pendingRequest = nil
                state = .awaitingConfig(ack)
                actions.append(.send(.startVideo(request)))
            } else if requestPipelined {
                state = .awaitingConfig(ack)
            } else {
                state = .ready(ack)
            }
            return actions

        case .videoConfig(let config):
            switch state {
            case .awaitingConfig(let ack), .streaming(let ack, _):
                state = .streaming(ack, config)
                return [.configured(config)]
            case .ready where videoStopped:
                // Sent before the agent saw our `stopVideo`.
                return []
            default:
                return fail(.protocolError, "unexpected videoConfig")
            }

        case .videoFailed(let failure):
            switch state {
            case .awaitingConfig(let ack), .streaming(let ack, _):
                state = .ready(ack)
                return [.videoFailed(failure)]
            case .ready:
                // A late answer to a request we no longer wait for.
                return [.videoFailed(failure)]
            default:
                return fail(.protocolError, "unexpected videoFailed")
            }

        case .hello, .startVideo, .requestKeyframe, .stats, .stopVideo, .clipboardPolicy, .clipboardRequest:
            return fail(.protocolError, "agent sent a client-only message")
        }
    }

    /// The session's timer fired while waiting for the agent.
    public mutating func timedOut() -> [Action] {
        switch state {
        case .awaitingAck, .awaitingConfig:
            return fail(.timeout, "the agent did not answer in time")
        case .idle, .ready, .streaming, .failed:
            return []
        }
    }

    /// True while the session should be running a timeout.
    public var isWaiting: Bool {
        switch state {
        case .awaitingAck, .awaitingConfig: true
        case .idle, .ready, .streaming, .failed: false
        }
    }

    private mutating func fail(_ code: Reject.Code, _ message: String) -> [Action] {
        state = .failed(code)
        return [.fail(Reject(code: code, message: message))]
    }
}

// MARK: - Agent

public struct AgentHandshake: Sendable {
    public struct Configuration: Sendable, Equatable {
        public var minVersion: UInt16
        public var maxVersion: UInt16
        public var agentName: String
        public var capabilities: Capabilities
        public var sessionID: String

        public init(
            minVersion: UInt16 = minSupportedProtocolVersion, maxVersion: UInt16 = protocolVersion,
            agentName: String, capabilities: Capabilities, sessionID: String
        ) {
            self.minVersion = minVersion
            self.maxVersion = maxVersion
            self.agentName = agentName
            self.capabilities = capabilities
            self.sessionID = sessionID
        }
    }

    public enum State: Sendable, Equatable {
        case awaitingHello
        /// Handshake done, no video running.
        case ready(version: UInt16)
        /// The session is starting capture for a `startVideo`; call `videoStarted` or `videoFailed`.
        case startingVideo(version: UInt16)
        case streaming(version: UInt16, VideoConfig)
        case failed(Reject.Code)
    }

    public enum Action: Sendable, Equatable {
        case send(ControlMessage)
        /// The client is accepted.
        case established(Hello, version: UInt16)
        /// Start (or reconfigure) the video source, then call `videoStarted` or `videoFailed`.
        case startVideo(StartVideo)
        case forceKeyframe(RequestKeyframe)
        case stats(ClientStats)
        /// Stop the video source (M4). The machine is back in `ready`; a start that is still in
        /// flight must be stopped when it completes.
        case stopVideo(StopVideo)
        /// Send was already queued where applicable; close the connection.
        case fail(Reject)
    }

    public private(set) var state: State = .awaitingHello
    public let configuration: Configuration

    public init(configuration: Configuration) {
        self.configuration = configuration
    }

    /// - Parameter busy: Another viewer already holds the agent. Only consulted for `hello`.
    public mutating func receive(_ message: ControlMessage, busy: Bool = false) -> [Action] {
        if case .failed = state { return [] }
        switch message {
        case .ping, .pong, .bye, .unknown:
            return []

        case .hello(let hello):
            guard case .awaitingHello = state else {
                return reject(.protocolError, "duplicate hello")
            }
            guard
                let version = negotiateVersion(
                    localMin: configuration.minVersion, localMax: configuration.maxVersion,
                    remoteMin: hello.minVersion, remoteMax: hello.maxVersion)
            else {
                return reject(
                    .versionMismatch,
                    "agent speaks \(configuration.minVersion)...\(configuration.maxVersion), client \(hello.minVersion)...\(hello.maxVersion)"
                )
            }
            guard !busy else {
                return reject(.busy, "another viewer is connected")
            }
            state = .ready(version: version)
            let ack = HelloAck(
                version: version, agentName: configuration.agentName,
                capabilities: configuration.capabilities, sessionID: configuration.sessionID)
            return [.send(.helloAck(ack)), .established(hello, version: version)]

        case .startVideo(let request):
            switch state {
            case .ready(let version), .streaming(let version, _):
                state = .startingVideo(version: version)
                return [.startVideo(request)]
            case .startingVideo:
                // The newest request wins; the session coalesces.
                return [.startVideo(request)]
            case .awaitingHello, .failed:
                return reject(.protocolError, "startVideo before hello")
            }

        case .requestKeyframe(let request):
            switch state {
            case .streaming: return [.forceKeyframe(request)]
            case .ready, .startingVideo: return []
            case .awaitingHello, .failed: return reject(.protocolError, "requestKeyframe before hello")
            }

        case .stats(let stats):
            if case .awaitingHello = state { return reject(.protocolError, "stats before hello") }
            return [.stats(stats)]

        case .stopVideo(let request):
            switch state {
            case .streaming(let version, _), .startingVideo(let version):
                state = .ready(version: version)
                return [.stopVideo(request)]
            case .ready: return []
            case .awaitingHello, .failed: return reject(.protocolError, "stopVideo before hello")
            }

        case .clipboardPolicy, .clipboardRequest, .clipboardAck:
            // Not part of the handshake (M7); the session handles them once the viewer is accepted.
            if case .awaitingHello = state { return reject(.protocolError, "clipboard message before hello") }
            return []

        case .helloAck, .reject, .videoConfig, .inputStatus, .videoFailed, .agentStats, .clipboardStatus:
            return reject(.protocolError, "client sent an agent-only message")
        }
    }

    /// The video source started; tells the client the configuration.
    public mutating func videoStarted(_ config: VideoConfig) -> [Action] {
        switch state {
        case .startingVideo(let version), .streaming(let version, _):
            state = .streaming(version: version, config)
            return [.send(.videoConfig(config))]
        case .awaitingHello, .ready, .failed:
            return []
        }
    }

    /// The video source could not start. The session stays connected without video, and the
    /// client is told why so it can stop waiting.
    public mutating func videoFailed(_ failure: VideoFailed) -> [Action] {
        guard case .startingVideo(let version) = state else { return [] }
        state = .ready(version: version)
        return [.send(.videoFailed(failure))]
    }

    /// The session's timer fired while waiting for `hello`.
    public mutating func timedOut() -> [Action] {
        guard case .awaitingHello = state else { return [] }
        return reject(.timeout, "no hello received")
    }

    private mutating func reject(_ code: Reject.Code, _ message: String) -> [Action] {
        state = .failed(code)
        let reject = Reject(code: code, message: message)
        // `timeout` is local only: there is nobody listening to tell.
        return code == .timeout ? [.fail(reject)] : [.send(.reject(reject)), .fail(reject)]
    }
}
