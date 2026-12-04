import Foundation
import RDInput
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

    /// A viewer that speaks the input stream.
    static let inputHello = Hello(
        deviceName: "Test iPhone", deviceModel: "iPhone18,1", appVersion: "0.1",
        capabilities: Capabilities(maxVideoWidth: 2868, maxVideoHeight: 1320, maxFps: 60, features: ["datagrams", "input"]))

    static func agent(
        handshakeTimeout: Duration = .seconds(5), inputWatchdogTimeout: Duration = .seconds(3),
        statsInterval: Duration = .seconds(1)
    ) -> AgentSession.Configuration {
        var configuration = base(handshakeTimeout: handshakeTimeout, inputWatchdogTimeout: inputWatchdogTimeout)
        configuration.statsInterval = statsInterval
        return configuration
    }

    private static func base(handshakeTimeout: Duration, inputWatchdogTimeout: Duration) -> AgentSession.Configuration {
        AgentSession.Configuration(
            agentName: "Test Mac", capabilities: capabilities, sessionID: "s-1", handshakeTimeout: handshakeTimeout,
            rejectGrace: .milliseconds(200), inputWatchdogTimeout: inputWatchdogTimeout,
            inputStatusPollInterval: .milliseconds(20))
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
    _ duration: Duration = .seconds(10) * ciSlack, _ operation: @escaping @Sendable () async throws -> T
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
    private let displayPoints: (width: Int, height: Int)?
    private let startDelay: Duration?
    private let (keyframeSignal, keyframeContinuation) = AsyncStream<RequestKeyframe>.makeStream()
    private var frameContinuation: AsyncStream<EncodedFrame>.Continuation?
    /// Every `setRate` the session made.
    private(set) var rateChanges: [VideoRate] = []
    /// What the "encoder" is set to: from the start request, then from `setRate`.
    private(set) var currentRate = VideoRate(bitrate: 8_000_000, fps: 30)
    private var pump: Task<Void, Never>?
    private var needsKeyframe = true

    struct StartFailed: Error, VideoFailureConvertible {
        var videoFailure: VideoFailed { VideoFailed(code: .permissionDenied, message: "Screen Recording is off") }
    }

    /// - Parameter startDelay: How long `start` takes, like a real capture start-up.
    /// - Parameter displayPoints: Put into every `VideoConfig`, as the Mac source does from M4 on.
    init(failStart: Bool = false, startDelay: Duration? = nil, displayPoints: (width: Int, height: Int)? = nil) {
        self.displayPoints = displayPoints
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
        needsKeyframe = true
        currentRate = VideoRate(bitrate: request.maxBitrate ?? 8_000_000, fps: request.fps)
        let config = VideoConfig(
            epoch: UInt8(startRequests.count - 1), codec: request.codec, width: request.maxWidth, height: request.maxHeight,
            fps: request.fps, bitrate: currentRate.bitrate, displayID: request.displayID ?? 1,
            displayWidthPoints: displayPoints?.width, displayHeightPoints: displayPoints?.height, cursor: request.cursor)
        return VideoStream(config: config, frames: frames)
    }

    func setRate(bitrate: Int, fps: Int) async {
        currentRate = VideoRate(bitrate: bitrate, fps: fps)
        rateChanges.append(currentRate)
    }

    /// Behaves like a busy screen from here on: emits frames in real time at the current frame
    /// rate, each as large as the current bitrate allows (times `share`), through the gate.
    func startPumping(share: Double = 1) {
        pump?.cancel()
        pump = Task { [weak self] in
            var index = 0
            while !Task.isCancelled {
                guard let interval = await self?.pumpOne(index, share: share) else { return }
                index += 1
                try? await Task.sleep(for: interval)
            }
        }
    }

    func stopPumping() {
        pump?.cancel()
        pump = nil
    }

    private func pumpOne(_ index: Int, share: Double) -> Duration {
        let size = Int(Double(currentRate.bitrate) * share / 8 / Double(currentRate.fps))
        if frameContinuation != nil, emit(sourceFrame(index, keyframe: needsKeyframe, payloadSize: size)) {
            needsKeyframe = false
        }
        return .seconds(1) / currentRate.fps
    }

    func requestKeyframe(_ request: RequestKeyframe) async {
        keyframeRequests.append(request)
        keyframeContinuation.yield(request)
    }

    func stop() async {
        stopCount += 1
        needsKeyframe = true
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
        source: (any VideoSource)? = nil, inputSink: (any InputSink)? = nil, cursorShapes: (any CursorShapeSource)? = nil,
        busy: Bool = false
    ) async throws -> Harness {
        let listener = try await transport.listen(on: .loopback(port: 0))
        let agent = Task {
            for try await connection in listener.connections {
                return AgentSession(
                    connection: connection, configuration: configuration, source: source, inputSink: inputSink,
                    cursorShapes: cursorShapes, isBusy: { busy })
            }
            throw TransportError.connectionClosed
        }
        let agentResult = Task { await (try await agent.value).run() }
        return Harness(
            listener: listener, endpoint: Endpoint(host: "127.0.0.1", port: listener.port), agent: agent,
            agentResult: agentResult)
    }
}

/// Polls until `condition` holds, failing the test (by timing out) if it never does.
func eventually(_ condition: @escaping @Sendable () async -> Bool) async throws {
    try await within {
        while !(await condition()) {
            try await Task.sleep(for: .milliseconds(2))
        }
    }
}

/// Collects a client session's events so a test can wait for, and look back at, any of them.
final class EventLog: Sendable {
    private let events = Mutex<[ClientSession.Event]>([])

    func append(_ event: ClientSession.Event) { events.withLock { $0.append(event) } }

    var all: [ClientSession.Event] { events.withLock { $0 } }

    var inputStatuses: [InputStatus] {
        all.compactMap { if case .inputStatus(let status) = $0 { status } else { nil } }
    }

    var cursors: [CursorReport] {
        all.compactMap { if case .cursor(let report) = $0 { report } else { nil } }
    }

    var isStreaming: Bool {
        all.contains { if case .state(.streaming) = $0 { true } else { false } }
    }
}

/// Upper bounds on wall-clock time stretch on CI (`CI` is set by GitHub Actions): shared runners stall for seconds
/// at a time while the parallel tests run, which says nothing about the code under test.
let ciSlack = ProcessInfo.processInfo.environment["CI"] == nil ? 1 : 5

/// A `CursorShapeSource` a test sets by hand.
final class FakeCursorShapes: CursorShapeSource {
    private let state = Mutex<(image: CursorImage?, calls: Int)>((nil, 0))

    init(_ image: CursorImage? = nil) { state.withLock { $0.image = image } }

    var image: CursorImage? {
        get { state.withLock { $0.image } }
        set { state.withLock { $0.image = newValue } }
    }

    /// How often the session asked.
    var calls: Int { state.withLock { $0.calls } }

    func currentCursor() -> CursorImage? {
        state.withLock {
            $0.calls += 1
            return $0.image
        }
    }

    /// A made-up image: the bytes only have to differ per `index`.
    static func image(_ index: Int, bytes: Int = 200) -> CursorImage {
        CursorImage(
            png: Data([0x89, 0x50, 0x4E, 0x47]) + Data(repeating: UInt8(truncatingIfNeeded: index), count: bytes) + Data("\(index)".utf8),
            width: 32, height: 32, hotX: 4, hotY: 3, pixelsPerPoint: 2)
    }
}
