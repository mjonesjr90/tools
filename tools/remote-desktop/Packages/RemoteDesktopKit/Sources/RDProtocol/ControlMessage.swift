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

    public init(displayID: UInt32? = nil, codec: String = "h264", maxWidth: Int, maxHeight: Int, fps: Int = 60) {
        self.displayID = displayID
        self.codec = codec
        self.maxWidth = maxWidth
        self.maxHeight = maxHeight
        self.fps = fps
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
    /// Target bitrate in bits per second.
    public var bitrate: Int
    public var displayID: UInt32

    public init(
        streamID: UInt8 = 1, epoch: UInt8 = 0, codec: String = "h264", width: Int, height: Int, fps: Int,
        bitrate: Int, displayID: UInt32
    ) {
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

    public init(
        framesReceived: UInt64 = 0, framesDisplayed: UInt64 = 0, framesDropped: UInt64 = 0,
        keyframeRequests: UInt64 = 0, bytesReceived: UInt64 = 0, lastFrameID: UInt32 = 0,
        latencyMs: Double = 0, rttMs: Double = 0
    ) {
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

    public var reason: String

    public init(reason: String = "") {
        self.reason = reason
    }
}
