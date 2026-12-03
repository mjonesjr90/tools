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
    /// - Parameter gate: The backpressure gate for this start. Each call gets a fresh one; stop
    ///   using the previous gate.
    func start(_ request: StartVideo, gate: FrameGate) async throws -> VideoStream
    /// The client lost sync; make the next frame a keyframe.
    func requestKeyframe(_ request: RequestKeyframe) async
    /// The session ended. Safe to call when not started.
    func stop() async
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
