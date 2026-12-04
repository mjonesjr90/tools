import RDMedia
import RDProtocol

/// What a `VideoSource` hands back when it starts: the configuration it chose and its frames.
public struct VideoStream: Sendable {
    /// What the source will actually produce. The session sends this to the viewer.
    public var config: VideoConfig
    /// Encoded frames in encode order, starting with a keyframe. The session reads this stream
    /// and sends each frame; it stamps `streamID`, `epoch` and `frameID` itself, so the source
    /// can leave those at their defaults. Finish the stream when capture stops.
    public var frames: AsyncStream<EncodedFrame>

    public init(config: VideoConfig, frames: AsyncStream<EncodedFrame>) {
        self.config = config
        self.frames = frames
    }
}

/// Where the agent's video comes from. The Mac app implements this with ScreenCaptureKit and the
/// encoder; tests use a fake.
///
/// Backpressure contract (docs/M1-DESIGN.md §5.1): before encoding a captured frame the source
/// calls `gate.tryEnter()` and **skips the frame** if that returns false. For every frame it then
/// yields into `VideoStream.frames`, the session calls `gate.leave()` once the frame has been
/// sent. If the source enters the gate but ends up yielding nothing (the encoder dropped the
/// frame or failed), the source calls `gate.leave()` itself.
public protocol VideoSource: Sendable {
    /// Starts capturing for `request`, or reconfigures a running capture. When called again the
    /// source finishes the previous `VideoStream.frames` and starts a new one with a keyframe,
    /// and bumps `VideoConfig.epoch`.
    ///
    /// The session has already settled what the two sides can do, so the source takes the request
    /// at its word (M4): `codec` is one both sides support (if the encoder for it cannot be made
    /// after all, fall back to H.264 and say so in `VideoConfig.codec`); `cursor` is `"local"` only
    /// if the viewer draws the pointer itself; `maxWidth` and `maxHeight` already include the rate
    /// controller's resolution step; and with adaptive rate control `maxBitrate` is the bitrate to
    /// **start** the encoder at (never above the quality ceiling for the size).
    /// - Parameter gate: The backpressure gate for this start. Each call gets a fresh one; stop
    ///   using the previous gate.
    func start(_ request: StartVideo, gate: FrameGate) async throws -> VideoStream
    /// The client lost sync; make the next frame a keyframe.
    func requestKeyframe(_ request: RequestKeyframe) async
    /// The session ended, or the viewer sent `stopVideo`. Safe to call when not started.
    func stop() async
    /// Changes the encoder's target bitrate and the capture frame rate of the running stream (M4
    /// rate control). No keyframe, no new epoch, no new `VideoStream`. Called a few times a
    /// second at most. The default does nothing, which suits fakes and a source with a fixed rate.
    func setRate(bitrate: Int, fps: Int) async
}

extension VideoSource {
    public func setRate(bitrate: Int, fps: Int) async {}
}

/// An error from `VideoSource.start` that knows which `VideoFailed` code describes it. Errors that
/// don't conform are reported to the viewer as `.other` with their description.
public protocol VideoFailureConvertible: Error {
    var videoFailure: VideoFailed { get }
}

/// Why a session is over.
public enum SessionEndReason: Sendable, Equatable {
    /// `stop()` was called on this side.
    case stopped
    /// The peer announced it was leaving.
    case peerSaidBye(String)
    /// The handshake failed: the agent refused, or one side broke the protocol.
    case rejected(Reject)
    /// The peer did not answer within the handshake timeout.
    case timedOut
    /// Client only: the connection could not be made.
    case connectFailed(String)
    /// The connection dropped without a goodbye.
    case connectionLost
    /// Client only: the agent no longer accepts this device's certificate. It was revoked, or
    /// the agent's list was reset: pair again. Reported when the agent says `bye("revoked")`, and
    /// when a fresh connection is closed before the agent has answered the hello (in TLS 1.3 a
    /// refused client certificate looks exactly like that; see `ClientSession.Configuration.refusalWindow`).
    case notPaired
    /// Client only: whoever answered at the agent's address presented another certificate than
    /// the one this device paired with. Nothing was sent to it.
    case agentIdentityMismatch
}

/// How an `AgentSession` sets the video bitrate (docs/M4-DESIGN.md §4.3).
public struct RateControlPolicy: Sendable, Equatable {
    /// False: the source keeps the bitrate it chose, as before M4.
    public var isAdaptive: Bool
    /// A ceiling below the quality ceiling of the picture size. `nil`: the quality ceiling only.
    public var maxBitrate: Int?
    public var minBitrate: Int
    /// Where the first stream of the session starts: the last good bitrate for this device and
    /// path, if the app remembers one. `nil`: `min(ceiling, 4 Mbit/s)`.
    public var startBitrate: Int?
    /// The ceiling while the viewer comes through a relay (`setPath(.relay)`).
    public var relayMaxBitrate = 3_000_000
    /// The ceiling while the viewer says it is on cellular and has sent no ceiling of its own.
    public var cellularMaxBitrate = 8_000_000
    /// The ceiling while the viewer says it is in Low Data Mode.
    public var constrainedMaxBitrate = 1_500_000
    /// Whether the resolution may step down for a viewer that does not list `"agentStats"`, that
    /// is, one from before M4. Off until such a viewer has been seen to follow a resolution
    /// change on the device (docs/M4-DESIGN.md §13 R3).
    public var scaleStepsForLegacyClients = false
    /// How often the rate controller is fed.
    public var interval: Duration = .milliseconds(250)
    public var tuning = RateController.Tuning()

    /// The behaviour before M4: whatever bitrate the source chose, for the whole stream.
    public static let fixed = RateControlPolicy(isAdaptive: false, maxBitrate: nil, minBitrate: 400_000, startBitrate: nil)

    public static func adaptive(maxBitrate: Int? = nil, minBitrate: Int = 400_000, startBitrate: Int? = nil) -> RateControlPolicy {
        RateControlPolicy(isAdaptive: true, maxBitrate: maxBitrate, minBitrate: minBitrate, startBitrate: startBitrate)
    }
}
