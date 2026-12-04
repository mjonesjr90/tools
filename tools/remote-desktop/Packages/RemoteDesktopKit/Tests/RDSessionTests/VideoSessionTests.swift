import Foundation
import RDMedia
import RDProtocol
@_spi(Insecure) import RDSecurity
import RDTransport
import Testing
@testable import RDSession

/// Video through both sessions: the agent sends one stream per frame, the client reorders.
@Suite struct VideoSessionTests {
    /// A client that has asked for video, with the agent's source ready to emit.
    struct Streaming {
        let harness: Harness
        let source: FakeVideoSource
        let client: ClientSession
        let run: Task<SessionEndReason, Never>
        let config: VideoConfig

        static func start(
            listenOn: any Transport, connectWith: (any Transport)? = nil,
            configuration: ClientSession.Configuration = Samples.client(video: Samples.start),
            agent: AgentSession.Configuration = Samples.agent()
        ) async throws -> Streaming {
            let source = FakeVideoSource()
            let harness = try await Harness.start(listenOn: listenOn, configuration: agent, source: source)
            let client = ClientSession(
                transport: connectWith ?? listenOn, endpoint: harness.endpoint, configuration: configuration)
            let run = Task { await client.run() }
            let config = try await firstEvent(in: client.events) { event -> VideoConfig? in
                if case .state(.streaming(_, let config)) = event { config } else { nil }
            }
            return Streaming(harness: harness, source: source, client: client, run: run, config: config)
        }

        func finish() async throws {
            await client.stop()
            _ = try await within { await run.value }
            _ = try await within { try await harness.agentResult.value }
            await harness.listener.stop()
        }
    }

    /// The in-memory stream ID of the agent's `index`-th frame (the agent opens no other streams).
    static func streamID(ofFrame index: UInt64) -> UInt64 { 1 + 4 * index }

    @Test func framesArriveInOrderWithSessionStampedIDs() async throws {
        let session = try await Streaming.start(listenOn: InMemoryTransport())
        let sent = (0..<50).map { sourceFrame($0, keyframe: $0 == 0) }
        let frames = session.client.frames
        let collector = Task { try await collectFrames(50, from: frames) }
        for frame in sent { try await session.source.emitWhenPossible(frame) }

        let received = try await collector.value
        #expect(received.map(\.frameID) == Array(0..<50))
        #expect(received.allSatisfy { $0.streamID == session.config.streamID && $0.epoch == session.config.epoch })
        #expect(received.map(\.payload) == sent.map(\.payload))
        #expect(received.map(\.captureTimestamp) == sent.map(\.captureTimestamp))
        #expect(received[0].isKeyframe && received[0].parameterSets == sent[0].parameterSets)
        #expect(await session.source.keyframeRequests.isEmpty)

        let stats = await session.client.videoStats
        #expect(stats.framesReceived == 50)
        #expect(stats.framesDropped == 0)
        #expect(stats.lastFrameID == 49)
        #expect(stats.bytesReceived > 50 * 64)
        try await session.finish()
    }

    @Test func aFrameThatArrivesLateIsPutBackInOrder() async throws {
        // Frame 3's stream is announced 150 ms late; 4…9 overtake it.
        let transport = InMemoryTransport(
            options: .init(streamDelay: { $0 == Self.streamID(ofFrame: 3) ? .milliseconds(150) : nil }))
        let session = try await Streaming.start(listenOn: transport)
        let frames = session.client.frames
        let collector = Task { try await collectFrames(10, from: frames) }
        for index in 0..<10 { try await session.source.emitWhenPossible(sourceFrame(index, keyframe: index == 0)) }

        let received = try await collector.value
        #expect(received.map(\.frameID) == Array(0..<10))
        #expect(await session.source.keyframeRequests.isEmpty)
        #expect(await session.client.videoStats.framesDropped == 0)
        try await session.finish()
    }

    @Test func aFrameThatNeverComesTriggersAKeyframeRequestAndRecovery() async throws {
        // Frame 2 is held back far longer than the client is willing to wait.
        let transport = InMemoryTransport(
            options: .init(streamDelay: { $0 == Self.streamID(ofFrame: 2) ? .seconds(30) : nil }))
        var configuration = Samples.client(video: Samples.start)
        configuration.reorder = .init(maxHeld: 30, maxWait: .milliseconds(60), keyframeRequestInterval: .seconds(5))
        let session = try await Streaming.start(listenOn: transport, configuration: configuration)
        let frames = session.client.frames
        let collector = Task { try await collectFrames(4, from: frames) }
        for index in 0..<5 { try await session.source.emitWhenPossible(sourceFrame(index, keyframe: index == 0)) }

        let source = session.source
        let request = try await within {
            for await request in source.keyframes { return request }
            throw TransportError.connectionClosed
        }
        #expect(request == RequestKeyframe(streamID: session.config.streamID, reason: .gap))

        // The source answers with a keyframe (frame 5), then carries on.
        try await session.source.emitWhenPossible(sourceFrame(5, keyframe: true))
        try await session.source.emitWhenPossible(sourceFrame(6))

        let received = try await collector.value
        #expect(received.map(\.frameID) == [0, 1, 5, 6])
        #expect(received.map(\.isKeyframe) == [true, false, true, false])
        let stats = await session.client.videoStats
        #expect(stats.keyframeRequests == 1)
        #expect(stats.framesDropped == 2)  // 3 and 4, which depended on the missing frame
        try await session.finish()
    }

    @Test func decoderTroubleWithholdsFramesUntilAKeyframe() async throws {
        let session = try await Streaming.start(listenOn: InMemoryTransport())
        let frames = session.client.frames
        let collector = Task { try await collectFrames(4, from: frames) }
        try await session.source.emitWhenPossible(sourceFrame(0, keyframe: true))
        try await session.source.emitWhenPossible(sourceFrame(1))
        // Wait until both are through, so the request lands between frame 1 and frame 2.
        let client = session.client
        try await within {
            while await client.videoStats.lastFrameID != 1 { try await Task.sleep(for: .milliseconds(2)) }
        }

        await session.client.requestKeyframe(.decodeError)
        await session.client.requestKeyframe(.decodeError)  // rate limited: only one goes out
        let source = session.source
        let request = try await within {
            for await request in source.keyframes { return request }
            throw TransportError.connectionClosed
        }
        #expect(request.reason == .decodeError)

        try await session.source.emitWhenPossible(sourceFrame(2))  // withheld: the decoder can't use it
        try await session.source.emitWhenPossible(sourceFrame(3, keyframe: true))
        try await session.source.emitWhenPossible(sourceFrame(4))
        let received = try await collector.value
        #expect(received.map(\.frameID) == [0, 1, 3, 4])
        #expect(await session.source.keyframeRequests.count == 1)
        try await session.finish()
    }

    @Test func theGateBoundsFramesInFlightAndEmptiesAgain() async throws {
        let session = try await Streaming.start(listenOn: InMemoryTransport())
        let frames = session.client.frames
        let collector = Task { try await collectFrames(40, from: frames) }
        // Emit as fast as possible: the gate, not the test, decides what gets through.
        var accepted = 0
        var skipped = 0
        var index = 0
        while accepted < 40 {
            if await session.source.emit(sourceFrame(index, keyframe: index == 0)) {
                accepted += 1
            } else {
                skipped += 1
                try await Task.sleep(for: .milliseconds(1))
            }
            index += 1
        }
        let received = try await collector.value
        // Skipped captures never reach the wire, so the IDs on the wire stay contiguous.
        #expect(received.map(\.frameID) == Array(0..<40))
        #expect(await session.source.peakInFlight <= FrameGate.defaultLimit)

        let gate = try #require(await session.source.gates.last)
        try await within {
            while gate.inFlight != 0 { try await Task.sleep(for: .milliseconds(2)) }
        }
        try await session.finish()
    }

    @Test func restartingVideoStartsANewEpochAndKeepsCounting() async throws {
        let session = try await Streaming.start(listenOn: InMemoryTransport())
        let frames = session.client.frames
        let collector = Task { try await collectFrames(4, from: frames) }
        try await session.source.emitWhenPossible(sourceFrame(0, keyframe: true))
        try await session.source.emitWhenPossible(sourceFrame(1))
        let client = session.client
        try await within {
            while await client.videoStats.lastFrameID != 1 { try await Task.sleep(for: .milliseconds(2)) }
        }

        await session.client.requestVideo(StartVideo(maxWidth: 1280, maxHeight: 800, fps: 60))
        let source = session.source
        try await within {
            while await source.startRequests.count < 2 { try await Task.sleep(for: .milliseconds(2)) }
        }
        try await session.source.emitWhenPossible(sourceFrame(2, keyframe: true))
        try await session.source.emitWhenPossible(sourceFrame(3))

        let received = try await collector.value
        #expect(received.map(\.frameID) == [0, 1, 2, 3])
        #expect(received.map(\.epoch) == [0, 0, 1, 1])
        #expect(await session.source.gates.count == 2)
        guard case .streaming(_, let config) = await session.client.state else {
            Issue.record("not streaming after the restart")
            return
        }
        #expect(config.epoch == 1 && config.width == 1280 && config.fps == 60)
        try await session.finish()
    }

    @Test func stopVideoStopsTheSourceAndVideoResumesOnTheSameConnection() async throws {
        let session = try await Streaming.start(listenOn: InMemoryTransport())
        let frames = session.client.frames
        let first = Task { try await collectFrames(1, from: frames) }
        try await session.source.emitWhenPossible(sourceFrame(0, keyframe: true))
        _ = try await first.value

        await session.client.stopVideo()
        guard case .ready = await session.client.state else {
            Issue.record("expected ready after stopVideo")
            return
        }
        try await eventually { await session.source.stopCount == 1 }
        // The session is still there: the same connection carries the next request.

        await session.client.requestVideo(Samples.start)
        try await eventually {
            if case .streaming(_, let config) = await session.client.state { config.epoch == 1 } else { false }
        }
        let second = Task { try await collectFrames(1, from: frames) }
        try await session.source.emitWhenPossible(sourceFrame(1, keyframe: true))
        let resumed = try await second.value
        #expect(resumed[0].epoch == 1 && resumed[0].frameID == 1)
        #expect(await session.source.startRequests.count == 2)
        try await session.finish()
    }

    @Test func aStopVideoDuringASlowStartStopsTheSourceAndAnnouncesNothing() async throws {
        let transport = InMemoryTransport()
        let source = FakeVideoSource(startDelay: .milliseconds(150))
        let harness = try await Harness.start(listenOn: transport, source: source)
        let connection = try await transport.connect(to: harness.endpoint)
        let control = FramedStream(try await connection.openStream(.control, direction: .bidirectional))
        try await control.send(.hello(Samples.hello))
        try await control.send(.startVideo(Samples.start))
        try await control.send(.stopVideo(StopVideo()))
        try await control.send(.ping(Ping(id: 1, sentAt: 1)))
        try await eventually { await source.stopCount == 1 }
        #expect(await source.startRequests.count == 1)
        // Then a start that goes through: its config is the first one the viewer sees.
        var again = Samples.start
        again.fps = 24
        try await control.send(.startVideo(again))
        let config: VideoConfig = try await within {
            for try await message in control.controlMessages() {
                if case .videoConfig(let config) = message { return config }
            }
            throw TransportError.connectionClosed
        }
        #expect(config.fps == 24)
        await connection.close(.normal)
        _ = try await within { try await harness.agentResult.value }
    }

    /// The M3 phone's order: `startVideo` only after the ack. And the agent advertises `stopVideo`.
    @Test func theM3StartOrderStillWorks() async throws {
        var configuration = Samples.client(video: Samples.start)
        configuration.pipelineStart = false
        let log = EventLog()
        let source = FakeVideoSource()
        let transport = InMemoryTransport()
        let harness = try await Harness.start(listenOn: transport, source: source)
        let client = ClientSession(transport: transport, endpoint: harness.endpoint, configuration: configuration)
        let events = client.events
        let watcher = Task { for await event in events { log.append(event) } }
        let run = Task { await client.run() }
        try await eventually { log.isStreaming }
        let states = log.all.compactMap { event -> String? in
            guard case .state(let state) = event else { return nil }
            switch state {
            case .ready: return "ready"
            case .startingVideo: return "startingVideo"
            case .streaming: return "streaming"
            default: return nil
            }
        }
        #expect(states == ["startingVideo", "streaming"] || states == ["ready", "startingVideo", "streaming"])
        guard case .streaming(let ack, _) = await client.state else {
            Issue.record("expected streaming")
            return
        }
        #expect(ack.capabilities.features.contains(Capabilities.stopVideoFeature))
        await client.stop()
        _ = try await within { await run.value }
        _ = try await within { try await harness.agentResult.value }
        watcher.cancel()
        await harness.listener.stop()
    }

    @Test func agentStatsCountWhatWasSentAndSkipped() async throws {
        let session = try await Streaming.start(
            listenOn: InMemoryTransport(), agent: Samples.agent(statsInterval: .milliseconds(40)))
        let agent = try await session.harness.agent.value
        let frames = session.client.frames
        let collector = Task { try await collectFrames(20, from: frames) }
        for index in 0..<20 { try await session.source.emitWhenPossible(sourceFrame(index, keyframe: index == 0, payloadSize: 1000)) }
        _ = try await collector.value
        // The source skipped whatever the gate refused, and the encoder "dropped" two frames.
        let gate = try #require(await session.source.gates.last)
        #expect(gate.tryEnter() && gate.tryEnter())
        gate.leave(abandoned: true)
        gate.leave(abandoned: true)
        let refused = gate.counters.refused

        let stats = try await firstEvent(in: agent.agentStats) { stats -> AgentStats? in
            stats.framesDroppedByEncoder == 2 ? stats : nil
        }
        #expect(stats.targetBitrate == session.config.bitrate && stats.targetFps == session.config.fps)
        // 20 frames of a kind byte, a 24-byte header and 1000 bytes; the keyframe adds an 11-byte parameter-set section.
        // (A runner that stalled for a second has already let some of them slide out of the window.)
        #expect(stats.encodedFps <= 20 && stats.sentBitrate <= (20 * 1025 + 11) * 8)
        if stats.encodedFps == 20 { #expect(stats.sentBitrate == (20 * 1025 + 11) * 8) }
        #expect(stats.framesSkipped == refused)
        #expect(stats.scale == 1 && stats.path == .unknown && stats.state == "fixed")
        #expect(stats.sendDelayMs >= 0 && stats.sendDelayMs < 1000 * Double(ciSlack))
        try await session.finish()
        // The stream ends with the session.
        try await within { for await _ in agent.agentStats {} }
    }

    @Test func bothSidesRecordTheConnectTimeline() async throws {
        let session = try await Streaming.start(listenOn: InMemoryTransport())
        let agent = try await session.harness.agent.value
        var early = await session.client.timeline
        #expect(early.firstFrameMs == nil)
        let frames = session.client.frames
        let collector = Task { try await collectFrames(2, from: frames) }
        try await session.source.emitWhenPossible(sourceFrame(0, keyframe: true))
        try await session.source.emitWhenPossible(sourceFrame(1))
        _ = try await collector.value
        try await eventually { await agent.timeline.firstFrameMs != nil }

        for timeline in [await session.client.timeline, await agent.timeline] {
            let points = [timeline.connectedMs, timeline.establishedMs, timeline.configuredMs, timeline.firstFrameMs].compactMap { $0 }
            #expect(points.count == 4)
            #expect(points == points.sorted())
            #expect(points.allSatisfy { $0 >= 0 && $0 < 10_000 * Double(ciSlack) })
        }
        #expect(await agent.timeline.connectedMs == 0)
        // Each point is recorded once: more frames and a restart change nothing.
        early = await session.client.timeline
        await session.client.requestVideo(Samples.start)
        try await eventually { await session.source.startRequests.count == 2 }
        try await eventually {
            if case .streaming(_, let config) = await session.client.state { config.epoch == 1 } else { false }
        }
        #expect(await session.client.timeline == early)
        try await session.finish()
    }

    @Test func statsReachTheAgentAndTheStatsStream() async throws {
        var configuration = Samples.client(video: Samples.start)
        configuration.statsInterval = .milliseconds(30)
        let session = try await Streaming.start(listenOn: InMemoryTransport(), configuration: configuration)
        let frames = session.client.frames
        let client = session.client
        let display = Task {
            for frame in try await collectFrames(5, from: frames) { await client.noteDisplayed(frame) }
        }
        for index in 0..<5 { try await session.source.emitWhenPossible(sourceFrame(index, keyframe: index == 0)) }
        try await display.value

        let agent = try await session.harness.agent.value
        let reported = try await firstEvent(in: agent.events) { event -> ClientStats? in
            if case .stats(let stats) = event, stats.framesDisplayed == 5 { stats } else { nil }
        }
        #expect(reported.framesReceived == 5)
        #expect(reported.lastFrameID == 4)
        #expect(reported.keyframeRequests == 0)

        let published = try await firstEvent(in: client.stats) { $0.framesDisplayed == 5 ? $0 : nil }
        #expect(published.framesReceived == 5)
        try await session.finish()
    }

    @Test func latencyUsesTheClockOffset() async throws {
        // Both ends share a clock here, so the offset is about zero and latency is simply
        // "now minus capture time".
        let session = try await Streaming.start(listenOn: InMemoryTransport())
        let client = session.client
        try await within {
            while await client.roundTrip == nil { try await Task.sleep(for: .milliseconds(2)) }
        }
        var frame = sourceFrame(0, keyframe: true)
        frame.captureTimestamp = MediaTimestamp(microseconds: MediaTimestamp.hostNow.microseconds - 40_000)
        await client.noteDisplayed(frame)
        let stats = await client.videoStats
        #expect(stats.framesDisplayed == 1)
        #expect(stats.latencyMs > 30 && stats.latencyMs < 1000)
        #expect(stats.rttMs >= 0)
        try await session.finish()
    }

    @Test func aConsumerThatFallsBehindGetsAKeyframeInsteadOfABrokenStream() async throws {
        var configuration = Samples.client(video: Samples.start)
        configuration.frameBufferLimit = 2
        configuration.reorder = .init(keyframeRequestInterval: .seconds(5))
        let session = try await Streaming.start(listenOn: InMemoryTransport(), configuration: configuration)
        // Nobody reads `frames`: 0 and 1 fill the buffer, 2 overflows.
        for index in 0..<3 { try await session.source.emitWhenPossible(sourceFrame(index, keyframe: index == 0)) }
        let source = session.source
        let request = try await within {
            for await request in source.keyframes { return request }
            throw TransportError.connectionClosed
        }
        #expect(request.reason == .gap)

        // The consumer wakes up, drains what was kept, and then gets the fresh keyframe.
        let frames = session.client.frames
        let collector = Task { try await collectFrames(4, from: frames) }
        let client = session.client
        try await within {
            while await client.videoStats.framesReceived < 3 { try await Task.sleep(for: .milliseconds(2)) }
        }
        try await Task.sleep(for: .milliseconds(50))
        try await session.source.emitWhenPossible(sourceFrame(3))  // withheld
        try await session.source.emitWhenPossible(sourceFrame(4, keyframe: true))
        try await session.source.emitWhenPossible(sourceFrame(5))
        let received = try await collector.value
        #expect(received.map(\.frameID) == [0, 1, 4, 5])
        try await session.finish()
    }

    @Test func framesStreamFinishesWhenTheSessionEnds() async throws {
        let session = try await Streaming.start(listenOn: InMemoryTransport())
        try await session.source.emitWhenPossible(sourceFrame(0, keyframe: true))
        let frames = session.client.frames
        let stats = session.client.stats
        let drained = Task {
            var count = 0
            for await _ in frames { count += 1 }
            for await _ in stats {}
            return count
        }
        let client = session.client
        try await within {
            while await client.videoStats.framesReceived < 1 { try await Task.sleep(for: .milliseconds(2)) }
        }
        try await session.finish()
        #expect(try await within { await drained.value } == 1)
        #expect(await session.source.stopCount == 1)
    }

    @Test func malformedAndUnknownStreamsAreIgnoredByTheClient() async throws {
        let transport = InMemoryTransport()
        let listener = try await transport.listen(on: .loopback(port: 0))
        let client = ClientSession(
            transport: transport, endpoint: Endpoint(host: "127.0.0.1", port: listener.port),
            configuration: Samples.client())
        let run = Task { await client.run() }
        let connection = try await within {
            for try await connection in listener.connections { return connection }
            throw TransportError.connectionClosed
        }
        // A hand-driven agent: accept the control stream, then send junk on other streams.
        let controlStream = try await within {
            for try await stream in connection.inboundStreams { return stream }
            throw TransportError.connectionClosed
        }
        _ = try await controlStream.readKindByte()
        let control = FramedStream(controlStream)
        try await control.send(
            .helloAck(HelloAck(version: protocolVersion, agentName: "Mac", capabilities: Samples.capabilities, sessionID: "s")))

        let unknown = try await connection.openStream(.unidirectional)
        try await unknown.send(Data([0xEE, 1, 2, 3]), endOfStream: true)
        let truncated = try await connection.openStream(.unidirectional)
        try await truncated.send(Data([StreamKind.video.rawValue, 24, 0, 1]), endOfStream: true)
        let empty = try await connection.openStream(.unidirectional)
        try await empty.send(Data(), endOfStream: true)
        // A good frame after the junk still gets through.
        var frame = sourceFrame(0, keyframe: true)
        frame.frameID = 0
        let good = try await connection.openStream(.unidirectional)
        try await good.send(Data([StreamKind.video.rawValue]) + (try VideoFrameCoding.encode(frame)), endOfStream: true)

        let received = try await collectFrames(1, from: client.frames)
        #expect(received == [frame])
        #expect(await client.videoStats.framesReceived == 1)
        await client.stop()
        #expect(try await within { await run.value } == .stopped)
        await listener.stop()
    }

    @Test func framesOfRealisticSizeArriveInOrderOverLoopbackQUIC() async throws {
        let identity = try Fixture.identity()
        let session = try await Streaming.start(
            listenOn: QUICTransport(tls: .insecure(identity: identity)), connectWith: QUICTransport(tls: .insecure()))
        // A 300 KB keyframe followed by small frames that are quick to overtake it.
        let sent = (0..<60).map { index in
            sourceFrame(index, keyframe: index == 0, payloadSize: index == 0 ? 300_000 : 2_000 + index * 37)
        }
        let frames = session.client.frames
        let collector = Task { try await collectFrames(60, from: frames) }
        for frame in sent { try await session.source.emitWhenPossible(frame) }

        let received = try await collector.value
        #expect(received.map(\.frameID) == Array(0..<60))
        #expect(received.map(\.payload) == sent.map(\.payload))
        #expect(await session.source.keyframeRequests.isEmpty)
        #expect(await session.source.peakInFlight <= FrameGate.defaultLimit)

        await session.client.stop()
        #expect(try await within { await session.run.value } == .stopped)
        _ = try await within { try await session.harness.agentResult.value }
        await session.harness.listener.stop()
    }
}
