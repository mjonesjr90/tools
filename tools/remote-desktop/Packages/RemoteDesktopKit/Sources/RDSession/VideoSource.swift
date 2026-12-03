import RDProtocol

/// Where the agent's video comes from. The Mac app implements this with ScreenCaptureKit and the
/// encoder; tests use a fake.
///
/// M1 step 8 covers the control plane only. Step 14 extends this protocol with the encoded-frame
/// stream and the backpressure gate (docs/M1-DESIGN.md §5.1).
public protocol VideoSource: Sendable {
    /// Starts capturing for `request`, or reconfigures a running capture.
    /// - Returns: What the source will actually produce.
    func start(_ request: StartVideo) async throws -> VideoConfig
    /// The client lost sync; make the next frame a keyframe.
    func requestKeyframe(_ request: RequestKeyframe) async
    /// The session ended. Safe to call when not started.
    func stop() async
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
}
