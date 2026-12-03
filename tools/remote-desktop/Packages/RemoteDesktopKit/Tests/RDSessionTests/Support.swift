import Foundation
import RDMedia
import RDProtocol
import RDSecurity
import RDTransport
import Synchronization
import Testing
@testable import RDSession

enum Samples {
    static let capabilities = Capabilities(maxVideoWidth: 2868, maxVideoHeight: 1320, maxFps: 60, features: ["datagrams"])
    static let hello = Hello(deviceName: "Test iPhone", deviceModel: "iPhone18,1", appVersion: "0.1", capabilities: capabilities)
    static let start = StartVideo(maxWidth: 1920, maxHeight: 1200, fps: 30)
    static let config = VideoConfig(width: 1920, height: 1200, fps: 30, bitrate: 8_000_000, displayID: 1)

    static func agent(handshakeTimeout: Duration = .seconds(5)) -> AgentSession.Configuration {
        AgentSession.Configuration(
            agentName: "Test Mac", capabilities: capabilities, sessionID: "s-1", handshakeTimeout: handshakeTimeout,
            rejectGrace: .milliseconds(200))
    }

    static func client(
        hello: Hello = hello, video: StartVideo? = nil, handshakeTimeout: Duration = .seconds(5)
    ) -> ClientSession.Configuration {
        ClientSession.Configuration(
            hello: hello, video: video, handshakeTimeout: handshakeTimeout, pingInterval: .milliseconds(20))
    }
}

enum Fixture {
    /// Fixture-only passphrase for the committed test identity. Never used outside tests.
    static let passphrase = "rdkit-test-fixture"

    static func identity() throws -> TLSIdentity {
        let url = try #require(Bundle.module.url(forResource: "test-identity", withExtension: "p12", subdirectory: "Fixtures"))
        return try TLSIdentity.importPKCS12(try Data(contentsOf: url), passphrase: passphrase)
    }
}

/// Bounds every wait so a broken test fails with `timedOut` instead of hanging the run.
func within<T: Sendable>(
    _ duration: Duration = .seconds(10), _ operation: @escaping @Sendable () async throws -> T
) async throws -> T {
    try await withTimeout(duration, operation)
}

/// Consumes `events` until `match` returns a value.
func firstEvent<Event: Sendable, T: Sendable>(
    in events: AsyncStream<Event>, _ match: @escaping @Sendable (Event) -> T?
) async throws -> T {
    try await within {
        for await event in events {
            if let value = match(event) { return value }
        }
        throw TransportError.connectionClosed
    }
}

/// A video source that records what it was asked to do and emits the frames a test gives it.
actor FakeVideoSource: VideoSource {
    private(set) var startRequests: [StartVideo] = []
    private(set) var keyframeRequests: [RequestKeyframe] = []
    private(set) var stopCount = 0
    private(set) var gates: [FrameGate] = []
    /// The most frames ever inside the current gate at once, sampled at each emit.
    private(set) var peakInFlight = 0
    private let failStart: Bool
    private let startDelay: Duration?
    private let (keyframeSignal, keyframeContinuation) = AsyncStream<RequestKeyframe>.makeStream()
    private var frameContinuation: AsyncStream<EncodedFrame>.Continuation?

    struct StartFailed: Error, VideoFailureConvertible {
        var videoFailure: VideoFailed { VideoFailed(code: .permissionDenied, message: "Screen Recording is off") }
    }

    /// - Parameter startDelay: How long `start` takes, like a real capture start-up.
    init(failStart: Bool = false, startDelay: Duration? = nil) {
        self.failStart = failStart
        self.startDelay = startDelay
    }

    nonisolated var keyframes: AsyncStream<RequestKeyframe> { keyframeSignal }

    func start(_ request: StartVideo, gate: FrameGate) async throws -> VideoStream {
        startRequests.append(request)
        if let startDelay { try? await Task.sleep(for: startDelay) }
        if failStart { throw StartFailed() }
        frameContinuation?.finish()
        let (frames, continuation) = AsyncStream<EncodedFrame>.makeStream()
        frameContinuation = continuation
        gates.append(gate)
        let config = VideoConfig(
            epoch: UInt8(startRequests.count - 1), width: request.maxWidth, height: request.maxHeight,
            fps: request.fps, bitrate: 8_000_000, displayID: request.displayID ?? 1)
        return VideoStream(config: config, frames: frames)
    }

    func requestKeyframe(_ request: RequestKeyframe) async {
        keyframeRequests.append(request)
        keyframeContinuation.yield(request)
    }

    func stop() async {
        stopCount += 1
        frameContinuation?.finish()
        frameContinuation = nil
    }

    /// Emits one frame the way a real source does: through the gate, or not at all.
    /// - Returns: False if the gate was full and the frame was skipped.
    @discardableResult
    func emit(_ frame: EncodedFrame) -> Bool {
        guard let gate = gates.last, let frameContinuation, gate.tryEnter() else { return false }
        peakInFlight = max(peakInFlight, gate.inFlight)
        frameContinuation.yield(frame)
        return true
    }

    /// Emits `frame`, waiting for room in the gate.
    func emitWhenPossible(_ frame: EncodedFrame) async throws {
        while !emit(frame) {
            try await Task.sleep(for: .milliseconds(1))
        }
    }
}

/// A frame as a source produces it: no stream, epoch or frame ID yet. `index` only varies the content.
func sourceFrame(_ index: Int, keyframe: Bool = false, payloadSize: Int = 64) -> EncodedFrame {
    var payload = Data(repeating: UInt8(truncatingIfNeeded: index), count: max(payloadSize, 8))
    payload[0] = keyframe ? 0x65 : 0x41
    return EncodedFrame(
        captureTimestamp: MediaTimestamp(microseconds: 5_000_000 + UInt64(index) * 16_667), isKeyframe: keyframe,
        parameterSets: keyframe ? [Data([0x67, 1, 2, 3]), Data([0x68, 4])] : [], payload: payload)
}

/// Reads `count` frames from a client session's frame stream.
func collectFrames(_ count: Int, from frames: AsyncStream<EncodedFrame>) async throws -> [EncodedFrame] {
    try await within {
        var result: [EncodedFrame] = []
        for await frame in frames {
            result.append(frame)
            if result.count == count { break }
        }
        return result
    }
}

/// An agent listening on an in-memory or QUIC transport, serving the first connection.
struct Harness: Sendable {
    let listener: any TransportListener
    let endpoint: Endpoint
    /// Resolves to the agent session for the first connection.
    let agent: Task<AgentSession, any Error>
    /// Resolves to the reason the agent session ended.
    let agentResult: Task<SessionEndReason, any Error>

    static func start(
        listenOn transport: any Transport, configuration: AgentSession.Configuration = Samples.agent(),
        source: (any VideoSource)? = nil, busy: Bool = false
    ) async throws -> Harness {
        let listener = try await transport.listen(on: .loopback(port: 0))
        let agent = Task {
            for try await connection in listener.connections {
                return AgentSession(connection: connection, configuration: configuration, source: source, isBusy: { busy })
            }
            throw TransportError.connectionClosed
        }
        let agentResult = Task { await (try await agent.value).run() }
        return Harness(
            listener: listener, endpoint: Endpoint(host: "127.0.0.1", port: listener.port), agent: agent,
            agentResult: agentResult)
    }
}
