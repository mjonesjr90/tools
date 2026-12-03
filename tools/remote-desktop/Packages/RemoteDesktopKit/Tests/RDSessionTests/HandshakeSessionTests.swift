import Foundation
import RDProtocol
import RDTransport
import Testing
@testable import RDSession

@Suite struct HandshakeSessionTests {
    @Test func handshakeCompletesAndRoundTripIsMeasured() async throws {
        let transport = InMemoryTransport()
        let harness = try await Harness.start(listenOn: transport)
        let client = ClientSession(transport: transport, endpoint: harness.endpoint, configuration: Samples.client())
        let run = Task { await client.run() }

        let roundTrip = try await firstEvent(in: client.events) { event -> RoundTrip? in
            if case .roundTrip(let roundTrip) = event { roundTrip } else { nil }
        }
        #expect(roundTrip.rttMs >= 0)
        #expect(await client.roundTrip != nil)
        guard case .ready(let ack) = await client.state else {
            Issue.record("expected ready, got \(await client.state)")
            return
        }
        #expect(ack.version == 1)
        #expect(ack.agentName == "Test Mac")
        #expect(ack.sessionID == "s-1")

        let agent = try await within { try await harness.agent.value }
        #expect(await agent.client == Samples.hello)

        await client.stop()
        #expect(try await within { await run.value } == .stopped)
        #expect(await client.state == .ended(.stopped))
        #expect(try await within { try await harness.agentResult.value } == .peerSaidBye("stopped"))
    }

    @Test func clientEventsReportEachStateInOrder() async throws {
        let transport = InMemoryTransport()
        let harness = try await Harness.start(listenOn: transport)
        let client = ClientSession(transport: transport, endpoint: harness.endpoint, configuration: Samples.client())
        let collector = Task {
            var states: [String] = []
            for await event in client.events {
                guard case .state(let state) = event else { continue }
                switch state {
                case .idle: states.append("idle")
                case .connecting: states.append("connecting")
                case .handshaking: states.append("handshaking")
                case .ready:
                    states.append("ready")
                    await client.stop()
                case .startingVideo: states.append("startingVideo")
                case .streaming: states.append("streaming")
                case .ended: states.append("ended")
                }
            }
            return states
        }
        _ = await client.run()
        #expect(try await within { await collector.value } == ["connecting", "handshaking", "ready", "ended"])
        _ = try await within { try await harness.agentResult.value }
    }

    @Test func videoRequestReachesTheSourceAndConfigComesBack() async throws {
        let transport = InMemoryTransport()
        let source = FakeVideoSource()
        let harness = try await Harness.start(listenOn: transport, source: source)
        let client = ClientSession(
            transport: transport, endpoint: harness.endpoint, configuration: Samples.client(video: Samples.start))
        let run = Task { await client.run() }

        let config = try await firstEvent(in: client.events) { event -> VideoConfig? in
            if case .state(.streaming(_, let config)) = event { config } else { nil }
        }
        #expect(config.width == 1920)
        #expect(config.fps == 30)
        #expect(await source.startRequests == [Samples.start])

        await client.requestKeyframe(.gap)
        let keyframe = try await within {
            for await request in source.keyframes { return request }
            throw TransportError.connectionClosed
        }
        #expect(keyframe == RequestKeyframe(streamID: config.streamID, reason: .gap))

        await client.stop()
        _ = try await within { await run.value }
        _ = try await within { try await harness.agentResult.value }
        #expect(await source.stopCount == 1)
    }

    @Test func videoCanBeRequestedAfterTheHandshake() async throws {
        let transport = InMemoryTransport()
        let source = FakeVideoSource()
        let harness = try await Harness.start(listenOn: transport, source: source)
        let client = ClientSession(transport: transport, endpoint: harness.endpoint, configuration: Samples.client())
        let run = Task { await client.run() }
        let agent = try await within { try await harness.agent.value }
        _ = try await firstEvent(in: agent.events) { event -> Bool? in
            if case .established = event { true } else { nil }
        }
        // The agent has accepted; give the client a moment to process the ack, then ask for video.
        try await within {
            while true {
                if case .ready = await client.state { return }
                try await Task.sleep(for: .milliseconds(5))
            }
        }
        var smaller = Samples.start
        smaller.fps = 60
        await client.requestVideo(smaller)
        let started = try await firstEvent(in: agent.events) { event -> VideoConfig? in
            if case .videoStarted(let config) = event { config } else { nil }
        }
        #expect(started.fps == 60)
        await client.stop()
        _ = try await within { await run.value }
    }

    @Test func agentWithoutASourceSaysSoAndStaysConnected() async throws {
        let transport = InMemoryTransport()
        let harness = try await Harness.start(listenOn: transport)
        let client = ClientSession(
            transport: transport, endpoint: harness.endpoint,
            configuration: Samples.client(video: Samples.start, handshakeTimeout: .milliseconds(300)))
        let run = Task { await client.run() }
        let failure = try await firstEvent(in: client.events) { event -> VideoFailed? in
            if case .videoFailed(let failure) = event { failure } else { nil }
        }
        #expect(failure.code == .noSource)
        // Well past the handshake timeout the session is still up, waiting for nothing.
        try await Task.sleep(for: .milliseconds(500))
        guard case .ready = await client.state else {
            Issue.record("expected ready, got \(await client.state)")
            return
        }
        await client.stop()
        #expect(try await within { await run.value } == .stopped)
        _ = try await within { try await harness.agentResult.value }
    }

    @Test func failingSourceTellsTheClientWhyAndARetryWorks() async throws {
        let transport = InMemoryTransport()
        let source = FakeVideoSource(failStart: true)
        let harness = try await Harness.start(listenOn: transport, source: source)
        let client = ClientSession(
            transport: transport, endpoint: harness.endpoint,
            configuration: Samples.client(video: Samples.start, handshakeTimeout: .seconds(2)))
        let run = Task { await client.run() }
        let clock = ContinuousClock()
        let start = clock.now

        let collected: [ClientSession.Event] = try await within {
            var events: [ClientSession.Event] = []
            var failures = 0
            for await event in client.events {
                events.append(event)
                guard case .videoFailed = event else { continue }
                failures += 1
                if failures == 2 { break }
                // The session is still connected, so asking again needs no reconnect.
                await client.requestVideo(Samples.start)
            }
            return events
        }
        let failures = collected.compactMap { event -> VideoFailed? in
            if case .videoFailed(let failure) = event { failure } else { nil }
        }
        #expect(failures == Array(repeating: VideoFailed(code: .permissionDenied, message: "Screen Recording is off"), count: 2))
        // Both answers came inside the timeout (a slow CI runner needs the generous one), and the client went
        // back to ready each time.
        #expect(clock.now - start < .seconds(2) * ciSlack)
        let states = collected.compactMap { event -> String? in
            switch event {
            case .state(.startingVideo): "starting"
            case .state(.ready): "ready"
            default: nil
            }
        }
        #expect(states == ["starting", "ready", "starting", "ready"])
        #expect(await source.startRequests.count == 2)

        // Nothing times out afterwards.
        try await Task.sleep(for: .milliseconds(600))
        guard case .ready = await client.state else {
            Issue.record("expected ready, got \(await client.state)")
            return
        }
        await client.stop()
        #expect(try await within { await run.value } == .stopped)
        _ = try await within { try await harness.agentResult.value }
    }

    @Test func clientStillTimesOutWhenAnOldAgentNeverAnswersStartVideo() async throws {
        let transport = InMemoryTransport()
        let listener = try await transport.listen(on: .loopback(port: 0))
        // An M1-style agent: accepts the session, then says nothing about video.
        let agent = Task {
            for try await connection in listener.connections {
                for try await stream in connection.inboundStreams {
                    guard try await stream.readKindByte() == StreamKind.control.rawValue else { continue }
                    let control = FramedStream(stream)
                    for try await message in control.controlMessages() {
                        if case .hello = message {
                            try await control.send(
                                .helloAck(HelloAck(version: 1, agentName: "Old Mac", capabilities: Samples.capabilities, sessionID: "s")))
                        }
                    }
                }
            }
        }
        let client = ClientSession(
            transport: transport, endpoint: Endpoint(host: "x", port: listener.port),
            configuration: Samples.client(video: Samples.start, handshakeTimeout: .milliseconds(200)))
        #expect(try await within { await client.run() } == .timedOut)
        agent.cancel()
        await listener.stop()
    }

    @Test func pingsAreAnsweredWhileASlowVideoStartIsRunning() async throws {
        let transport = InMemoryTransport()
        let source = FakeVideoSource(startDelay: .milliseconds(400))
        let harness = try await Harness.start(listenOn: transport, source: source)
        let connection = try await transport.connect(to: harness.endpoint)
        let control = FramedStream(try await connection.openStream(.control, direction: .bidirectional))
        try await control.send(.hello(Samples.hello))
        try await control.send(.startVideo(Samples.start))
        try await control.send(.ping(Ping(id: 1, sentAt: 1)))
        try await control.send(.ping(Ping(id: 2, sentAt: 2)))

        let clock = ContinuousClock()
        let start = clock.now
        let replies: [(String, Duration)] = try await within {
            var replies: [(String, Duration)] = []
            for try await message in control.controlMessages() {
                switch message {
                case .helloAck: replies.append(("ack", clock.now - start))
                case .pong(let pong): replies.append(("pong\(pong.id)", clock.now - start))
                case .videoConfig: replies.append(("config", clock.now - start))
                default: break
                }
                if replies.count == 4 { break }
            }
            return replies
        }
        // The pongs overtake the video start instead of queueing behind it.
        #expect(replies.map(\.0) == ["ack", "pong1", "pong2", "config"])
        // Relative, not absolute: a busy CI runner can be late with everything, but the pongs must still come
        // before the video start finishes.
        #expect(replies[2].1 < replies[3].1)
        #expect(replies[3].1 >= .milliseconds(350))
        await connection.close(.normal)
        _ = try await within { try await harness.agentResult.value }
    }

    @Test func aStartVideoDuringAStartIsCoalesced() async throws {
        let transport = InMemoryTransport()
        let source = FakeVideoSource(startDelay: .milliseconds(100))
        let harness = try await Harness.start(listenOn: transport, source: source)
        let connection = try await transport.connect(to: harness.endpoint)
        let control = FramedStream(try await connection.openStream(.control, direction: .bidirectional))
        try await control.send(.hello(Samples.hello))
        var requests: [StartVideo] = []
        for fps in [30, 24, 15, 60] {
            var request = Samples.start
            request.fps = fps
            requests.append(request)
            try await control.send(.startVideo(request))
        }
        let configs: [VideoConfig] = try await within {
            var configs: [VideoConfig] = []
            for try await message in control.controlMessages() {
                guard case .videoConfig(let config) = message else { continue }
                configs.append(config)
                if config.fps == 60 { break }
            }
            return configs
        }
        // The first request was already running; of the three that arrived meanwhile only the newest ran.
        #expect(configs.map(\.fps) == [30, 60])
        #expect(await source.startRequests == [requests[0], requests[3]])
        await connection.close(.normal)
        _ = try await within { try await harness.agentResult.value }
    }

    @Test func versionMismatchIsRejected() async throws {
        let transport = InMemoryTransport()
        let harness = try await Harness.start(listenOn: transport)
        var hello = Samples.hello
        hello.minVersion = 7
        hello.maxVersion = 9
        let client = ClientSession(transport: transport, endpoint: harness.endpoint, configuration: Samples.client(hello: hello))
        let outcome1 = try await within { await client.run() }
        guard case .rejected(let reject) = outcome1 else {
            Issue.record("expected a rejection")
            return
        }
        #expect(reject.code == .versionMismatch)
        let outcome2 = try await within { try await harness.agentResult.value }
        guard case .rejected(let agentReject) = outcome2 else {
            Issue.record("expected the agent to record the rejection")
            return
        }
        #expect(agentReject.code == .versionMismatch)
    }

    @Test func secondViewerIsToldTheAgentIsBusy() async throws {
        let transport = InMemoryTransport()
        let harness = try await Harness.start(listenOn: transport, busy: true)
        let client = ClientSession(transport: transport, endpoint: harness.endpoint, configuration: Samples.client())
        let outcome3 = try await within { await client.run() }
        guard case .rejected(let reject) = outcome3 else {
            Issue.record("expected a rejection")
            return
        }
        #expect(reject.code == .busy)
        _ = try await within { try await harness.agentResult.value }
    }

    @Test func clientTimesOutWhenTheAgentNeverAnswers() async throws {
        let transport = InMemoryTransport()
        let listener = try await transport.listen(on: .loopback(port: 0))
        // Accept the connection but never serve it.
        let silent = Task {
            var held: [any TransportConnection] = []
            for try await connection in listener.connections { held.append(connection) }
            return held.count
        }
        let client = ClientSession(
            transport: transport, endpoint: Endpoint(host: "x", port: listener.port),
            configuration: Samples.client(handshakeTimeout: .milliseconds(150)))
        let clock = ContinuousClock()
        let start = clock.now
        #expect(try await within { await client.run() } == .timedOut)
        #expect(clock.now - start < .seconds(3) * ciSlack)
        await listener.stop()
        _ = try await within { try await silent.value }
    }

    @Test func agentTimesOutWhenTheClientNeverSaysHello() async throws {
        let transport = InMemoryTransport()
        let harness = try await Harness.start(listenOn: transport, configuration: Samples.agent(handshakeTimeout: .milliseconds(150)))
        let connection = try await transport.connect(to: harness.endpoint)
        // Opens the control stream but stays silent.
        _ = try await connection.openStream(.control, direction: .bidirectional)
        #expect(try await within { try await harness.agentResult.value } == .timedOut)
    }

    @Test func connectFailureIsReported() async throws {
        let transport = InMemoryTransport()
        let client = ClientSession(transport: transport, endpoint: Endpoint(host: "x", port: 9), configuration: Samples.client())
        let outcome4 = try await within { await client.run() }
        guard case .connectFailed = outcome4 else {
            Issue.record("expected connectFailed")
            return
        }
        // run() is single use.
        guard case .connectFailed = await client.run() else {
            Issue.record("expected the recorded reason")
            return
        }
    }

    @Test func agentStopTellsTheClient() async throws {
        let transport = InMemoryTransport()
        let harness = try await Harness.start(listenOn: transport)
        let client = ClientSession(transport: transport, endpoint: harness.endpoint, configuration: Samples.client())
        let run = Task { await client.run() }
        let agent = try await within { try await harness.agent.value }
        _ = try await firstEvent(in: agent.events) { event -> Bool? in
            if case .established = event { true } else { nil }
        }
        await agent.stop(reason: "listening turned off")
        #expect(try await within { await run.value } == .peerSaidBye("listening turned off"))
        #expect(try await within { try await harness.agentResult.value } == .stopped)
    }

    @Test func droppedConnectionIsReportedAsLost() async throws {
        let transport = InMemoryTransport()
        let harness = try await Harness.start(listenOn: transport)
        let connection = try await transport.connect(to: harness.endpoint)
        let control = FramedStream(try await connection.openStream(.control, direction: .bidirectional))
        try await control.send(.hello(Samples.hello))
        let agent = try await within { try await harness.agent.value }
        _ = try await firstEvent(in: agent.events) { event -> Bool? in
            if case .established = event { true } else { nil }
        }
        await connection.close(.normal)
        #expect(try await within { try await harness.agentResult.value } == .connectionLost)
    }

    @Test func agentIgnoresStreamsOfUnknownKindAndUnknownMessages() async throws {
        let transport = InMemoryTransport()
        let harness = try await Harness.start(listenOn: transport)
        let connection = try await transport.connect(to: harness.endpoint)

        // A stream kind from the future, before the control stream.
        let future = try await connection.openStream(.unidirectional)
        try await future.send(Data([0x7E, 1, 2, 3]), endOfStream: true)

        let stream = try await connection.openStream(.control, direction: .bidirectional)
        let control = FramedStream(stream)
        try await control.send(Frame(rawKind: 0xEE, payload: [1, 2, 3]))  // unknown frame kind
        try await stream.send(Data(Frame(kind: .control, payload: Array(#"{"type":"teleport","body":{}}"#.utf8)).encoded()))
        try await control.send(.hello(Samples.hello))
        try await control.send(.ping(Ping(id: 5, sentAt: 123)))

        let replies: [ControlMessage] = try await within {
            var replies: [ControlMessage] = []
            for try await message in control.controlMessages() {
                replies.append(message)
                if replies.count == 2 { break }
            }
            return replies
        }
        guard case .helloAck = replies[0], case .pong(let pong) = replies[1] else {
            Issue.record("unexpected replies \(replies)")
            return
        }
        #expect(pong.id == 5)
        #expect(pong.sentAt == 123)
        await connection.close(.normal)
        _ = try await within { try await harness.agentResult.value }
    }

    @Test func malformedControlMessageEndsTheSession() async throws {
        let transport = InMemoryTransport()
        let harness = try await Harness.start(listenOn: transport)
        let connection = try await transport.connect(to: harness.endpoint)
        let stream = try await connection.openStream(.control, direction: .bidirectional)
        try await stream.send(Data(Frame(kind: .control, payload: Array("not json".utf8)).encoded()))
        #expect(try await within { try await harness.agentResult.value } == .connectionLost)
    }

    @Test func stopBeforeRunEndsImmediately() async throws {
        let transport = InMemoryTransport()
        let client = ClientSession(transport: transport, endpoint: Endpoint(host: "x", port: 9), configuration: Samples.client())
        await client.stop()
        #expect(try await within { await client.run() } == .stopped)
    }
}
