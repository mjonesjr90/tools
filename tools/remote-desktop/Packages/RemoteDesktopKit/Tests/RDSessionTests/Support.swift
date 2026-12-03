import Foundation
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

/// A video source that records what it was asked to do.
actor FakeVideoSource: VideoSource {
    private(set) var startRequests: [StartVideo] = []
    private(set) var keyframeRequests: [RequestKeyframe] = []
    private(set) var stopCount = 0
    private let failStart: Bool
    private let (keyframeSignal, keyframeContinuation) = AsyncStream<RequestKeyframe>.makeStream()

    struct StartFailed: Error {}

    init(failStart: Bool = false) {
        self.failStart = failStart
    }

    nonisolated var keyframes: AsyncStream<RequestKeyframe> { keyframeSignal }

    func start(_ request: StartVideo) async throws -> VideoConfig {
        startRequests.append(request)
        if failStart { throw StartFailed() }
        return VideoConfig(
            epoch: UInt8(startRequests.count - 1), width: request.maxWidth, height: request.maxHeight,
            fps: request.fps, bitrate: 8_000_000, displayID: request.displayID ?? 1)
    }

    func requestKeyframe(_ request: RequestKeyframe) async {
        keyframeRequests.append(request)
        keyframeContinuation.yield(request)
    }

    func stop() async {
        stopCount += 1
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
