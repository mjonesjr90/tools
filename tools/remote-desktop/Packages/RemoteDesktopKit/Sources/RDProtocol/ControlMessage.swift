import Foundation

/// A message on the control stream. Encoded as JSON inside a `Frame` of kind `.control`
/// (see `ControlCodec`).
///
/// Evolution rules: fields added after protocol version 1 must be optional, and a message
/// type this build doesn't know decodes to `.unknown` and is ignored.
public enum ControlMessage: Sendable, Equatable {
    /// Client → agent. Always the first message.
    case hello(Hello)
    /// Agent → client. The handshake succeeded.
    case helloAck(HelloAck)
    /// Agent → client, followed by closing the connection.
    case reject(Reject)
    /// Client → agent. Start (or reconfigure) the video stream.
    case startVideo(StartVideo)
    /// Agent → client. Sent before the first frame and again on every reconfiguration.
    case videoConfig(VideoConfig)
    /// Client → agent.
    case requestKeyframe(RequestKeyframe)
    /// Client → agent, about once a second.
    case stats(ClientStats)
    /// Either way. Measures round-trip time and clock offset.
    case ping(Ping)
    case pong(Pong)
    /// Either way. The sender is about to close.
    case bye(Bye)
    /// Agent → client (M2). Whether input can be injected; sent after `helloAck` when both sides
    /// list the `"input"` feature, and again whenever a field changes.
    case inputStatus(InputStatus)
    /// Agent → client (M2). Sent instead of `videoConfig` when the video source cannot start.
    /// The session stays connected; the client may ask again.
    case videoFailed(VideoFailed)
    /// Client → agent (M4). Stop the video source; the session, input stream and pings stay.
    /// `startVideo` resumes. Sent only to an agent that lists the `"stopVideo"` feature.
    case stopVideo(StopVideo)
    /// Agent → client (M4). What the agent's side of the link is doing, about once a second while
    /// streaming. Sent only to a client that lists the `"agentStats"` feature.
    case agentStats(AgentStats)
    /// Client → agent (M7). Whether the agent may send its clipboard unasked, and how much of it.
    /// Sent only when both sides list the `"clipboard"` feature, as are the three below.
    case clipboardPolicy(ClipboardPolicy)
    /// Agent → client (M7). Whether the Mac's clipboard can be read and written; sent after
    /// `helloAck` and again whenever a field changes.
    case clipboardStatus(ClipboardStatus)
    /// Client → agent (M7). Send the clipboard as it is now, once.
    case clipboardRequest(ClipboardRequest)
    /// Receiver → sender (M7). What became of a clipboard transfer, or of a request that sent none.
    case clipboardAck(ClipboardAck)
    /// A type this build doesn't know. Never sent.
    case unknown(type: String)
}

public struct Capabilities: Sendable, Equatable, Codable {
    /// Codec names, most preferred first. M1: `["h264"]`.
    public var videoCodecs: [String]
    public var maxVideoWidth: Int
    public var maxVideoHeight: Int
    public var maxFps: Int
    /// An open set of feature flags, for example `"datagrams"`. Unknown flags are ignored.
    public var features: [String]

    public init(
        videoCodecs: [String] = ["h264"], maxVideoWidth: Int, maxVideoHeight: Int, maxFps: Int = 60,
        features: [String] = []
    ) {
        self.videoCodecs = videoCodecs
        self.maxVideoWidth = maxVideoWidth
        self.maxVideoHeight = maxVideoHeight
        self.maxFps = maxFps
        self.features = features
    }
}

extension Capabilities {
    /// Agent: can hide the cursor in the video and send its shape. Client: draws the pointer itself.
    public static let cursorFeature = "cursor"
    /// Agent: understands `stopVideo`.
    public static let stopVideoFeature = "stopVideo"
    /// Client: wants `agentStats`.
    public static let agentStatsFeature = "agentStats"
    /// Agent: has a pasteboard and serves clipboard transfers. Client: sends and accepts them (M7).
    public static let clipboardFeature = "clipboard"
}

/// Picks the codec for a video stream (docs/M4-DESIGN.md §2.1): `requested` if the client lists it
/// and the agent supports it; else the first of the client's list the agent supports; else `"h264"`.
public func negotiateCodec(requested: String, client: [String], agent: [String]) -> String {
    if client.contains(requested), agent.contains(requested) { return requested }
    return client.first(where: agent.contains) ?? "h264"
}

public struct Hello: Sendable, Equatable, Codable {
    public var minVersion: UInt16
    public var maxVersion: UInt16
    public var deviceName: String
    public var deviceModel: String
    public var appVersion: String
    public var capabilities: Capabilities

    public init(
        minVersion: UInt16 = minSupportedProtocolVersion, maxVersion: UInt16 = protocolVersion,
        deviceName: String, deviceModel: String, appVersion: String, capabilities: Capabilities
    ) {
        self.minVersion = minVersion
        self.maxVersion = maxVersion
        self.deviceName = deviceName
        self.deviceModel = deviceModel
        self.appVersion = appVersion
        self.capabilities = capabilities
    }
}

public struct HelloAck: Sendable, Equatable, Codable {
    /// The protocol version the agent chose for this session.
    public var version: UInt16
    public var agentName: String
    public var capabilities: Capabilities
    public var sessionID: String

    public init(version: UInt16, agentName: String, capabilities: Capabilities, sessionID: String) {
        self.version = version
        self.agentName = agentName
        self.capabilities = capabilities
        self.sessionID = sessionID
    }
}

public struct Reject: Sendable, Equatable, Codable {
    /// Why the agent refused. Stored as a string so a code added later still decodes.
    public struct Code: RawRepresentable, Sendable, Hashable, Codable {
        public var rawValue: String
        public init(rawValue: String) { self.rawValue = rawValue }

        public static let versionMismatch = Code(rawValue: "versionMismatch")
        public static let busy = Code(rawValue: "busy")
        public static let unauthorized = Code(rawValue: "unauthorized")
        public static let protocolError = Code(rawValue: "protocolError")
        /// Local only: the peer did not answer in time. Never sent.
        public static let timeout = Code(rawValue: "timeout")

        public init(from decoder: any Decoder) throws {
            rawValue = try decoder.singleValueContainer().decode(String.self)
        }

        public func encode(to encoder: any Encoder) throws {
            var container = encoder.singleValueContainer()
            try container.encode(rawValue)
        }
    }

    public var code: Code
    public var message: String

    public init(code: Code, message: String = "") {
        self.code = code
        self.message = message
    }
}

public struct StartVideo: Sendable, Equatable, Codable {
    /// `nil` means the main display.
    public var displayID: UInt32?
    public var codec: String
    /// The agent fits the display into this box, keeping its aspect ratio.
    public var maxWidth: Int
    public var maxHeight: Int
    /// The frame rate the client wants (for example 60 or 30). The agent may send fewer;
    /// `VideoConfig.fps` says what it actually chose.
    public var fps: Int
    /// M4. Where the pointer is drawn: `"video"` (the default, also for `nil`) or `"local"`, where
    /// the agent leaves it out of the picture and the client draws it. Honoured only when both
    /// sides list the `"cursor"` feature; `VideoConfig.cursor` says what the agent does.
    public var cursor: String?
    /// M4. The client's ceiling for the video bitrate, in bits per second. `nil`: the agent decides.
    public var maxBitrate: Int?

    public static let cursorInVideo = "video"
    public static let cursorLocal = "local"

    public init(
        displayID: UInt32? = nil, codec: String = "h264", maxWidth: Int, maxHeight: Int, fps: Int = 60,
        cursor: String? = nil, maxBitrate: Int? = nil
    ) {
        self.displayID = displayID
        self.codec = codec
        self.maxWidth = maxWidth
        self.maxHeight = maxHeight
        self.fps = fps
        self.cursor = cursor
        self.maxBitrate = maxBitrate
    }
}

public struct VideoConfig: Sendable, Equatable, Codable {
    /// Identifies the video stream in every frame header. M1 always uses 1.
    public var streamID: UInt8
    /// Incremented on each reconfiguration; frames carry the epoch they were encoded under.
    public var epoch: UInt8
    public var codec: String
    public var width: Int
    public var height: Int
    public var fps: Int
    /// Target bitrate in bits per second. With rate control (M4) this is the starting target.
    public var bitrate: Int
    public var displayID: UInt32
    /// M4. The streamed display's size in Mac points.
    public var displayWidthPoints: Int?
    public var displayHeightPoints: Int?
    /// M4. The streamed display's full pixel size, the most a client can usefully ask for.
    public var nativeWidth: Int?
    public var nativeHeight: Int?
    /// M4. Where the pointer is for this epoch: `"video"` or `"local"` (see `StartVideo.cursor`).
    /// `nil` from an older agent means it is in the video.
    public var cursor: String?

    public init(
        streamID: UInt8 = 1, epoch: UInt8 = 0, codec: String = "h264", width: Int, height: Int, fps: Int,
        bitrate: Int, displayID: UInt32, displayWidthPoints: Int? = nil, displayHeightPoints: Int? = nil,
        nativeWidth: Int? = nil, nativeHeight: Int? = nil, cursor: String? = nil
    ) {
        self.displayWidthPoints = displayWidthPoints
        self.displayHeightPoints = displayHeightPoints
        self.nativeWidth = nativeWidth
        self.nativeHeight = nativeHeight
        self.cursor = cursor
        self.streamID = streamID
        self.epoch = epoch
        self.codec = codec
        self.width = width
        self.height = height
        self.fps = fps
        self.bitrate = bitrate
        self.displayID = displayID
    }
}

public struct VideoFailed: Sendable, Equatable, Codable {
    /// Why video could not start. Stored as a string so a code added later still decodes.
    public struct Code: RawRepresentable, Sendable, Hashable, Codable {
        public var rawValue: String
        public init(rawValue: String) { self.rawValue = rawValue }

        /// The agent lacks the Screen Recording permission.
        public static let permissionDenied = Code(rawValue: "permissionDenied")
        public static let displayNotFound = Code(rawValue: "displayNotFound")
        public static let encoderFailed = Code(rawValue: "encoderFailed")
        /// This agent has nothing to capture with.
        public static let noSource = Code(rawValue: "noSource")
        /// Anything else; `message` has the detail.
        public static let other = Code(rawValue: "other")

        public init(from decoder: any Decoder) throws {
            rawValue = try decoder.singleValueContainer().decode(String.self)
        }

        public func encode(to encoder: any Encoder) throws {
            var container = encoder.singleValueContainer()
            try container.encode(rawValue)
        }
    }

    public var code: Code
    public var message: String

    public init(code: Code, message: String = "") {
        self.code = code
        self.message = message
    }
}

public struct RequestKeyframe: Sendable, Equatable, Codable {
    public struct Reason: RawRepresentable, Sendable, Hashable, Codable {
        public var rawValue: String
        public init(rawValue: String) { self.rawValue = rawValue }

        public static let start = Reason(rawValue: "start")
        public static let gap = Reason(rawValue: "gap")
        public static let decodeError = Reason(rawValue: "decodeError")
        public static let foreground = Reason(rawValue: "foreground")

        public init(from decoder: any Decoder) throws {
            rawValue = try decoder.singleValueContainer().decode(String.self)
        }

        public func encode(to encoder: any Encoder) throws {
            var container = encoder.singleValueContainer()
            try container.encode(rawValue)
        }
    }

    public var streamID: UInt8
    public var reason: Reason

    public init(streamID: UInt8 = 1, reason: Reason) {
        self.streamID = streamID
        self.reason = reason
    }
}

public struct ClientStats: Sendable, Equatable, Codable {
    public var framesReceived: UInt64
    public var framesDisplayed: UInt64
    public var framesDropped: UInt64
    public var keyframeRequests: UInt64
    public var bytesReceived: UInt64
    public var lastFrameID: UInt32
    /// Capture-to-enqueue latency, smoothed, in milliseconds.
    public var latencyMs: Double
    public var rttMs: Double
    /// M4. The kind of network the client is on: `"wifi"`, `"cellular"`, `"wired"` or `"other"`.
    public var network: String?
    /// M4. The client is in Low Data Mode.
    public var constrained: Bool?

    public init(
        framesReceived: UInt64 = 0, framesDisplayed: UInt64 = 0, framesDropped: UInt64 = 0,
        keyframeRequests: UInt64 = 0, bytesReceived: UInt64 = 0, lastFrameID: UInt32 = 0,
        latencyMs: Double = 0, rttMs: Double = 0, network: String? = nil, constrained: Bool? = nil
    ) {
        self.network = network
        self.constrained = constrained
        self.framesReceived = framesReceived
        self.framesDisplayed = framesDisplayed
        self.framesDropped = framesDropped
        self.keyframeRequests = keyframeRequests
        self.bytesReceived = bytesReceived
        self.lastFrameID = lastFrameID
        self.latencyMs = latencyMs
        self.rttMs = rttMs
    }
}

public struct Ping: Sendable, Equatable, Codable {
    public var id: UInt32
    /// Microseconds on the sender's clock.
    public var sentAt: UInt64

    public init(id: UInt32, sentAt: UInt64) {
        self.id = id
        self.sentAt = sentAt
    }
}

public struct Pong: Sendable, Equatable, Codable {
    /// Echoed from the ping.
    public var id: UInt32
    public var sentAt: UInt64
    /// Microseconds on the responder's clock when the ping arrived.
    public var receivedAt: UInt64

    public init(id: UInt32, sentAt: UInt64, receivedAt: UInt64) {
        self.id = id
        self.sentAt = sentAt
        self.receivedAt = receivedAt
    }
}

public struct Bye: Sendable, Equatable, Codable {
    /// The reason an agent gives when it ends a session because the device was revoked.
    public static let revoked = "revoked"
    /// The reason an agent gives when the same device connected again and took the session over (M4).
    public static let replaced = "replaced"

    public var reason: String

    public init(reason: String = "") {
        self.reason = reason
    }
}

public struct StopVideo: Sendable, Equatable, Codable {
    public var streamID: UInt8

    public init(streamID: UInt8 = 1) {
        self.streamID = streamID
    }
}

/// The agent's view of the video link, about once a second (docs/M4-DESIGN.md §2.2).
public struct AgentStats: Sendable, Equatable, Codable {
    /// How the viewer reaches the agent. Stored as a string so a value added later still decodes.
    public struct Path: RawRepresentable, Sendable, Hashable, Codable {
        public var rawValue: String
        public init(rawValue: String) { self.rawValue = rawValue }

        /// Peer to peer over Tailscale.
        public static let direct = Path(rawValue: "direct")
        /// Through a DERP relay.
        public static let relay = Path(rawValue: "relay")
        /// The same machine or the local network, outside Tailscale.
        public static let local = Path(rawValue: "local")
        public static let unknown = Path(rawValue: "unknown")

        public init(from decoder: any Decoder) throws {
            rawValue = try decoder.singleValueContainer().decode(String.self)
        }

        public func encode(to encoder: any Encoder) throws {
            var container = encoder.singleValueContainer()
            try container.encode(rawValue)
        }
    }

    /// What the rate controller asked the encoder for, in bits per second.
    public var targetBitrate: Int
    /// Bytes actually sent over the last second, times 8.
    public var sentBitrate: Int
    /// Frames sent over the last second.
    public var encodedFps: Double
    public var targetFps: Int
    /// Captures refused by the `FrameGate` because the network was behind. Session total.
    public var framesSkipped: UInt64
    /// Frames that entered the gate but that the encoder dropped or failed. Session total.
    public var framesDroppedByEncoder: UInt64
    /// From the encoder's output to the send returning, worst of the last second, in milliseconds.
    public var sendDelayMs: Double
    /// The resolution step in use: 1, 0.75 or 0.5.
    public var scale: Double
    public var path: Path
    /// The DERP region code when relayed (`"nyc"`).
    public var relayRegion: String?
    /// The rate controller's state (`RateController.State` raw value), for the overlay.
    public var state: String
    /// QUIC's own smoothed round-trip time, when the stack reports it.
    public var transportRttMs: Double?
    public var retransmitPercent: Double?
    /// Why the rate last changed (`"gate 31% refused"`, `"probe"`), for the detailed overlay and the log.
    public var reason: String?

    public init(
        targetBitrate: Int, sentBitrate: Int = 0, encodedFps: Double = 0, targetFps: Int, framesSkipped: UInt64 = 0,
        framesDroppedByEncoder: UInt64 = 0, sendDelayMs: Double = 0, scale: Double = 1, path: Path = .unknown,
        relayRegion: String? = nil, state: String = "", transportRttMs: Double? = nil, retransmitPercent: Double? = nil,
        reason: String? = nil
    ) {
        self.reason = reason
        self.targetBitrate = targetBitrate
        self.sentBitrate = sentBitrate
        self.encodedFps = encodedFps
        self.targetFps = targetFps
        self.framesSkipped = framesSkipped
        self.framesDroppedByEncoder = framesDroppedByEncoder
        self.sendDelayMs = sendDelayMs
        self.scale = scale
        self.path = path
        self.relayRegion = relayRegion
        self.state = state
        self.transportRttMs = transportRttMs
        self.retransmitPercent = retransmitPercent
    }
}

// MARK: - Clipboard (M7, docs/M7-DESIGN.md §3.3)

/// What the agent may send unasked.
public struct ClipboardPolicy: Sendable, Equatable, Codable {
    /// Send every copy made on the Mac while the session lasts.
    public var push: Bool
    /// The most the client takes, by type.
    public var limits: ClipboardLimits

    public init(push: Bool, limits: ClipboardLimits = .init()) {
        self.push = push
        self.limits = limits
    }
}

public struct ClipboardStatus: Sendable, Equatable, Codable {
    public static let reasonOff = "off"
    public static let reasonDenied = "denied"
    public static let reasonAsk = "ask"

    public var canRead: Bool
    public var canWrite: Bool
    /// Why not, or what stands in the way: `"off"` (sharing is switched off on the Mac),
    /// `"denied"` (macOS refuses), `"ask"` (macOS will ask at the Mac). An open set.
    public var reason: String?

    public init(canRead: Bool = true, canWrite: Bool = true, reason: String? = nil) {
        self.canRead = canRead
        self.canWrite = canWrite
        self.reason = reason
    }

    public static let off = ClipboardStatus(canRead: false, canWrite: false, reason: reasonOff)
}

public struct ClipboardRequest: Sendable, Equatable, Codable {
    public var limits: ClipboardLimits

    public init(limits: ClipboardLimits = .init()) {
        self.limits = limits
    }
}

public struct ClipboardAck: Sendable, Equatable, Codable {
    /// Stored as a string so a result added later still decodes.
    public struct Result: RawRepresentable, Sendable, Hashable, Codable {
        public var rawValue: String
        public init(rawValue: String) { self.rawValue = rawValue }

        /// Written to the receiver's clipboard.
        public static let applied = Result(rawValue: "applied")
        /// The same content was already there; nothing was written.
        public static let unchanged = Result(rawValue: "unchanged")
        public static let tooLarge = Result(rawValue: "tooLarge")
        /// No representation of a type the receiver knows.
        public static let unsupported = Result(rawValue: "unsupported")
        /// Sharing is off, or (for a request) the clipboard is private.
        public static let refused = Result(rawValue: "refused")
        /// A request found nothing to send.
        public static let empty = Result(rawValue: "empty")
        public static let failed = Result(rawValue: "failed")
        /// Local only: a newer copy replaced this one before it was through. Never sent.
        public static let superseded = Result(rawValue: "superseded")

        public init(from decoder: any Decoder) throws {
            rawValue = try decoder.singleValueContainer().decode(String.self)
        }

        public func encode(to encoder: any Encoder) throws {
            var container = encoder.singleValueContainer()
            try container.encode(rawValue)
        }
    }

    /// The transfer's sequence; 0 for the answer to a request that sent no transfer.
    public var sequence: UInt32
    public var result: Result
    public var summary: ClipboardSummary?

    public init(sequence: UInt32, result: Result, summary: ClipboardSummary? = nil) {
        self.sequence = sequence
        self.result = result
        self.summary = summary
    }
}
