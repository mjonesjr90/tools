import CoreGraphics
import Foundation
import RDInput
import RDProtocol
import RDTransport
import Testing
@testable import RDSession

/// Input end to end over the in-memory transport: `ClientSession.sendInput` → input stream →
/// `InputReceiver` → `InputInjector` → `RecordingInputSink`, and cursor reports back.
@Suite struct InputSessionTests {
    /// A connected client and agent with input negotiated and the first `inputStatus` received.
    private struct Rig {
        let transport = InMemoryTransport()
        let sink: RecordingInputSink
        let harness: Harness
        let client: ClientSession
        let run: Task<SessionEndReason, Never>
        /// Everything the client has published, for assertions that look back.
        let log: EventLog

        init(
            sink: RecordingInputSink = RecordingInputSink(), agent: AgentSession.Configuration = Samples.agent(),
            source: (any VideoSource)? = FakeVideoSource(), hello: Hello = Samples.inputHello, video: StartVideo? = Samples.start
        ) async throws {
            self.sink = sink
            harness = try await Harness.start(listenOn: transport, configuration: agent, source: source, inputSink: sink)
            let client = ClientSession(
                transport: transport, endpoint: harness.endpoint, configuration: Samples.client(hello: hello, video: video))
            self.client = client
            let log = EventLog()
            self.log = log
            Task { for await event in client.events { log.append(event) } }
            run = Task { await client.run() }
        }

        /// Waits until the agent has said input is on and (if video was asked for) video is streaming.
        func ready(video: Bool = true) async throws {
            try await eventually { [log] in
                log.inputStatuses.last?.enabled == true && log.cursors.first != nil && (!video || log.isStreaming)
            }
        }

        func finish() async throws {
            await client.stop()
            _ = try await within { await run.value }
            _ = try await within { try await harness.agentResult.value }
        }
    }

    @Test func eventsArriveInOrderAndCursorReportsAcknowledgeThem() async throws {
        let rig = try await Rig()
        try await rig.ready()
        // Before anything is sent the client already knows where the pointer is.
        try await eventually { [log = rig.log] in log.cursors.last?.onStreamedDisplay == true }
        #expect(rig.log.cursors.last?.ackSeq == 0)
        #expect(rig.log.cursors.last?.displayID == 1)

        let script: [InputEvent] = [
            .moveAbsolute(epoch: 0, x: 0, y: 0),
            .button(.left, down: true, clickCount: 1),
            .key(.shift, .down),
            .moveRelative(dx: 100, dy: 50),
            .button(.left, down: false, clickCount: 1),
            .key(.ansiA, .down),
            .key(.ansiA, .up),
            .key(.shift, .up),
            .text("hi"),
            .scroll(dx: 0, dy: 3, phase: .began, momentum: .none, lineUnits: false),
        ]
        // One at a time, each acknowledged, so nothing merges and the sequence numbers are known.
        for (index, event) in script.enumerated() {
            rig.client.sendInput(event)
            try await eventually { [log = rig.log] in log.cursors.last?.ackSeq == UInt32(index + 1) }
        }
        #expect(rig.client.inputSeq == UInt32(script.count))
        #expect(
            rig.sink.events == [
                .mouse(.moved, at: .zero, button: .left, clickCount: 0, deltaX: -756, deltaY: -491, flags: []),
                .mouse(.down, at: .zero, button: .left, clickCount: 1, deltaX: 0, deltaY: 0, flags: []),
                .key(.shift, down: true, isRepeat: false, flags: .shift),
                .mouse(.dragged, at: CGPoint(x: 100, y: 50), button: .left, clickCount: 1, deltaX: 100, deltaY: 50, flags: .shift),
                .mouse(.up, at: CGPoint(x: 100, y: 50), button: .left, clickCount: 1, deltaX: 0, deltaY: 0, flags: .shift),
                .key(.ansiA, down: true, isRepeat: false, flags: .shift),
                .key(.ansiA, down: false, isRepeat: false, flags: .shift),
                .key(.shift, down: false, isRepeat: false, flags: []),
                .text("hi"),
                .scroll(dx: 0, dy: 3, phase: .began, momentum: .none, lineUnits: false, flags: []),
            ])
        // The last report is where the pointer ended up: (100, 50) of 1512×982.
        let last = try #require(rig.log.cursors.last)
        #expect(abs(Int(last.x) - 4334) <= 1 && abs(Int(last.y) - 3337) <= 1)
        #expect(last.visible)
        let agent = try await within { try await rig.harness.agent.value }
        #expect(agent.inputEventsApplied == UInt64(script.count))
        try await rig.finish()
    }

    @Test func aBurstKeepsItsOrderAndIsFullyAcknowledged() async throws {
        let rig = try await Rig()
        try await rig.ready()
        // Keys never merge, so every one must come out, in order, whatever the batching.
        let keys: [KeyCode] = [.ansiA, .ansiB, .ansiC, .ansiD, .ansiE]
        for round in 0..<200 {
            let key = keys[round % keys.count]
            rig.client.sendInput(.key(key, .down))
            rig.client.sendInput(.moveRelative(dx: 1, dy: 0))
            rig.client.sendInput(.moveRelative(dx: 1, dy: 0))
            rig.client.sendInput(.key(key, .up))
        }
        // Sequence numbers are assigned as events leave the outbox, so "all applied" has two parts.
        try await eventually { [client = rig.client, log = rig.log] in
            !client.hasPendingInput && log.cursors.last?.ackSeq == client.inputSeq
        }
        let posted = rig.sink.events
        var expectedKeys: [InjectedEvent] = []
        for round in 0..<200 {
            expectedKeys.append(.key(keys[round % keys.count], down: true, isRepeat: false, flags: []))
            expectedKeys.append(.key(keys[round % keys.count], down: false, isRepeat: false, flags: []))
        }
        #expect(posted.filter { if case .key = $0 { true } else { false } } == expectedKeys)
        // Moves between the same two keys may have merged, but none of the distance is lost.
        var travel = 0
        for case .mouse(.moved, _, _, _, let deltaX, _, _) in posted { travel += deltaX }
        #expect(travel == 400)
        // 800 events went in; merging can only have made the wire count smaller.
        #expect(rig.client.inputSeq <= 800 && rig.client.inputSeq >= 600)
        try await rig.finish()
    }

    @Test func noInputStreamWhenTheAgentLacksInput() async throws {
        let transport = InMemoryTransport()
        let harness = try await Harness.start(listenOn: transport)  // no sink
        let client = ClientSession(
            transport: transport, endpoint: harness.endpoint, configuration: Samples.client(hello: Samples.inputHello))
        let run = Task { await client.run() }
        let ack = try await firstEvent(in: client.events) { event -> HelloAck? in
            if case .state(.ready(let ack)) = event { ack } else { nil }
        }
        #expect(!ack.capabilities.features.contains("input"))
        client.sendInput(.key(.ansiA, .down))
        try await Task.sleep(for: .milliseconds(100))
        // Dropped, not queued: nothing was numbered, and no status ever came.
        #expect(client.inputSeq == 0)
        #expect(await client.inputStatus == nil)
        await client.stop()
        _ = try await within { await run.value }
        _ = try await within { try await harness.agentResult.value }
    }

    @Test func noInputWhenTheClientDoesNotListTheFeature() async throws {
        let rig = try await Rig(hello: Samples.hello, video: nil)
        let agent = try await within { try await rig.harness.agent.value }
        try await eventually { await agent.client != nil }
        // The agent knows the client before the client has read the HelloAck; wait for that side too.
        let client = rig.client
        try await eventually { if case .ready = await client.state { true } else { false } }
        // The agent advertises input (it has a sink) but this viewer didn't ask for it.
        guard case .ready(let ack) = await rig.client.state else {
            Issue.record("expected ready")
            return
        }
        #expect(ack.capabilities.features.contains("input"))
        rig.client.sendInput(.key(.ansiA, .down))
        try await Task.sleep(for: .milliseconds(100))
        #expect(rig.sink.events.isEmpty)
        #expect(rig.log.inputStatuses.isEmpty)
        try await rig.finish()
    }

    @Test func anInputStreamBeforeHelloIsIgnored() async throws {
        let transport = InMemoryTransport()
        let sink = RecordingInputSink()
        let harness = try await Harness.start(listenOn: transport, inputSink: sink)
        let connection = try await transport.connect(to: harness.endpoint)

        // Input first, before anyone has said hello.
        let early = try await connection.openStream(.input, direction: .bidirectional)
        try await early.send(Data(InputCodec.encode(.key(.ansiA, .down), seq: 1).encoded()))
        try await Task.sleep(for: .milliseconds(50))

        let control = FramedStream(try await connection.openStream(.control, direction: .bidirectional))
        try await control.send(.hello(Samples.inputHello))
        let status: InputStatus = try await within {
            for try await message in control.controlMessages() {
                if case .inputStatus(let status) = message { return status }
            }
            throw TransportError.connectionClosed
        }
        #expect(status.enabled)
        #expect(status.doubleClickMs == 500)
        try await early.send(Data(InputCodec.encode(.key(.ansiB, .down), seq: 2).encoded()))
        try await Task.sleep(for: .milliseconds(50))
        #expect(sink.events.isEmpty)

        // The proper stream, opened after the handshake, works; a second one does not.
        let input = try await connection.openStream(.input, direction: .bidirectional)
        try await input.send(Data(InputCodec.encode(.key(.ansiC, .down), seq: 1).encoded()))
        try await eventually { sink.events.count == 1 }
        let second = try await connection.openStream(.input, direction: .bidirectional)
        try await second.send(Data(InputCodec.encode(.key(.ansiD, .down), seq: 1).encoded()))
        try await Task.sleep(for: .milliseconds(50))
        #expect(sink.events == [.key(.ansiC, down: true, isRepeat: false, flags: [])])

        await connection.close(.normal)
        _ = try await within { try await harness.agentResult.value }
    }

    @Test func unknownAndMalformedEventsAreSkipped() async throws {
        let transport = InMemoryTransport()
        let sink = RecordingInputSink()
        let harness = try await Harness.start(listenOn: transport, inputSink: sink)
        let connection = try await transport.connect(to: harness.endpoint)
        let control = FramedStream(try await connection.openStream(.control, direction: .bidirectional))
        try await control.send(.hello(Samples.inputHello))
        let agent = try await within { try await harness.agent.value }
        try await eventually { await agent.client != nil }

        let input = try await connection.openStream(.input, direction: .bidirectional)
        var bytes: [UInt8] = []
        bytes += Frame(kind: .input, payload: [0x7E, 0, 0, 0, 1, 1, 2, 3]).encoded()  // an event type from the future
        bytes += Frame(rawKind: 0xEE, payload: [1]).encoded()  // a frame kind from the future
        bytes += Frame(kind: .input, payload: [0x05, 0, 0, 0, 2]).encoded()  // a truncated key event
        bytes += InputCodec.encode(.key(.ansiA, .down), seq: 3).encoded()
        try await input.send(Data(bytes))
        try await eventually { sink.events.count == 1 }
        #expect(sink.events == [.key(.ansiA, down: true, isRepeat: false, flags: [])])

        // A cursor report comes back on the same stream with the last applied seq.
        let report: CursorReport = try await within {
            var decoder = FrameDecoder(maxPayloadSize: InputCodec.maxPayloadSize)
            while true {
                let chunk = try await input.receive(atMost: 1024)
                for frame in try decoder.append(chunk.data) {
                    if let report = try InputCodec.decodeReport(frame), report.ackSeq == 3 { return report }
                }
                if chunk.endOfStream { throw TransportError.connectionClosed }
            }
        }
        #expect(report.visible)
        await connection.close(.normal)
        _ = try await within { try await harness.agentResult.value }
        // The dropped connection released the key.
        #expect(sink.events.last == .key(.ansiA, down: false, isRepeat: false, flags: []))
    }

    /// Holds Cmd, A and the left button, and waits until the agent has them.
    private func holdThings(_ rig: Rig) async throws {
        rig.client.sendInput(.key(.command, .down))
        rig.client.sendInput(.key(.ansiA, .down))
        rig.client.sendInput(.button(.left, down: true, clickCount: 1))
        try await eventually { [sink = rig.sink] in sink.events.count == 3 }
        rig.sink.removeAll()
    }

    private static func releases(at point: CGPoint) -> [InjectedEvent] {
        [
            .key(.ansiA, down: false, isRepeat: false, flags: .command),
            .mouse(.up, at: point, button: .left, clickCount: 1, deltaX: 0, deltaY: 0, flags: .command),
            .key(.command, down: false, isRepeat: false, flags: []),
        ]
    }

    @Test func clientReleaseAllReleasesEverything() async throws {
        let rig = try await Rig()
        try await rig.ready()
        try await holdThings(rig)
        rig.client.sendInput(.releaseAll)
        try await eventually { [sink = rig.sink] in sink.events.count == 3 }
        #expect(rig.sink.events == Self.releases(at: CGPoint(x: 756, y: 491)))
        try await rig.finish()
        // Nothing was left to release at the end.
        #expect(rig.sink.events.count == 3)
    }

    @Test func clientStopReleasesEverything() async throws {
        let rig = try await Rig()
        try await rig.ready()
        try await holdThings(rig)
        try await rig.finish()
        #expect(rig.sink.events == Self.releases(at: CGPoint(x: 756, y: 491)))
    }

    @Test func aDroppedConnectionReleasesEverything() async throws {
        let transport = InMemoryTransport()
        let sink = RecordingInputSink()
        let harness = try await Harness.start(listenOn: transport, inputSink: sink)
        let connection = try await transport.connect(to: harness.endpoint)
        let control = FramedStream(try await connection.openStream(.control, direction: .bidirectional))
        try await control.send(.hello(Samples.inputHello))
        let agent = try await within { try await harness.agent.value }
        try await eventually { await agent.client != nil }
        let input = try await connection.openStream(.input, direction: .bidirectional)
        var bytes: [UInt8] = []
        for (index, event) in [InputEvent.key(.command, .down), .key(.ansiA, .down), .button(.left, down: true, clickCount: 1)].enumerated() {
            bytes += InputCodec.encode(event, seq: UInt32(index + 1)).encoded()
        }
        try await input.send(Data(bytes))
        try await eventually { sink.events.count == 3 }
        sink.removeAll()

        await connection.close(.normal)
        #expect(try await within { try await harness.agentResult.value } == .connectionLost)
        // By the time `run()` has returned, the releases are posted.
        #expect(sink.events == Self.releases(at: CGPoint(x: 756, y: 491)))
    }

    @Test func theInputStreamEndingAloneReleasesEverything() async throws {
        let transport = InMemoryTransport()
        let sink = RecordingInputSink()
        let harness = try await Harness.start(listenOn: transport, inputSink: sink)
        let connection = try await transport.connect(to: harness.endpoint)
        let control = FramedStream(try await connection.openStream(.control, direction: .bidirectional))
        try await control.send(.hello(Samples.inputHello))
        let agent = try await within { try await harness.agent.value }
        try await eventually { await agent.client != nil }
        let input = try await connection.openStream(.input, direction: .bidirectional)
        try await input.send(Data(InputCodec.encode(.key(.ansiA, .down), seq: 1).encoded()), endOfStream: true)
        try await eventually { sink.events.count == 2 }
        #expect(sink.events.last == .key(.ansiA, down: false, isRepeat: false, flags: []))
        await connection.close(.normal)
        _ = try await within { try await harness.agentResult.value }
    }

    @Test func thePingWatchdogReleasesWhenTheViewerGoesQuiet() async throws {
        let transport = InMemoryTransport()
        let sink = RecordingInputSink()
        let harness = try await Harness.start(
            listenOn: transport, configuration: Samples.agent(inputWatchdogTimeout: .milliseconds(300)), inputSink: sink)
        let connection = try await transport.connect(to: harness.endpoint)
        let control = FramedStream(try await connection.openStream(.control, direction: .bidirectional))
        try await control.send(.hello(Samples.inputHello))
        let agent = try await within { try await harness.agent.value }
        try await eventually { await agent.client != nil }
        let input = try await connection.openStream(.input, direction: .bidirectional)
        try await input.send(Data(InputCodec.encode(.key(.ansiA, .down), seq: 1).encoded()))
        try await eventually { sink.events.count == 1 }

        // While pings keep coming, the key stays down well past the timeout.
        for id in 1...6 {
            try await Task.sleep(for: .milliseconds(100))
            try await control.send(.ping(Ping(id: UInt32(id), sentAt: 0)))
        }
        #expect(sink.events.count == 1)

        // Then the phone goes silent with the connection still open.
        let clock = ContinuousClock()
        let quietSince = clock.now
        try await eventually { sink.events.count == 2 }
        #expect(sink.events.last == .key(.ansiA, down: false, isRepeat: false, flags: []))
        #expect(clock.now - quietSince >= .milliseconds(150))
        #expect(clock.now - quietSince < .seconds(2) * ciSlack)

        // A repeat for the released key is dropped; a fresh press works.
        try await input.send(Data(InputCodec.encode(.key(.ansiA, .repeat), seq: 2).encoded()))
        try await input.send(Data(InputCodec.encode(.key(.ansiB, .down), seq: 3).encoded()))
        try await eventually { sink.events.count == 3 }
        #expect(sink.events.last == .key(.ansiB, down: true, isRepeat: false, flags: []))
        await connection.close(.normal)
        _ = try await within { try await harness.agentResult.value }
    }

    @Test func inputStatusReachesTheClientAndChangesAreResent() async throws {
        let sink = RecordingInputSink(status: InputStatus(enabled: false, reason: .accessibilityDenied, doubleClickMs: 400))
        let rig = try await Rig(sink: sink, video: nil)
        try await eventually { [log = rig.log] in !log.inputStatuses.isEmpty }
        #expect(rig.log.inputStatuses == [InputStatus(enabled: false, reason: .accessibilityDenied, doubleClickMs: 400)])
        #expect(await rig.client.inputStatus?.reason == .accessibilityDenied)

        // View-only: events are acknowledged but nothing is posted.
        try await eventually { [log = rig.log] in !log.cursors.isEmpty }
        rig.client.sendInput(.key(.ansiA, .down))
        try await eventually { [log = rig.log] in log.cursors.last?.ackSeq == 1 }
        #expect(sink.events.isEmpty)

        // The user grants Accessibility: the session notices by itself.
        sink.status = InputStatus(enabled: true, doubleClickMs: 400)
        try await eventually { [log = rig.log] in log.inputStatuses.count == 2 }
        #expect(rig.log.inputStatuses.last == InputStatus(enabled: true, doubleClickMs: 400))
        rig.client.sendInput(.key(.ansiB, .down))
        try await eventually { sink.events.count == 1 }

        // A field changes (a password field took focus): sent again. No change: not sent again.
        sink.status = InputStatus(enabled: true, secureInput: true, doubleClickMs: 400)
        try await eventually { [log = rig.log] in log.inputStatuses.count == 3 }
        try await Task.sleep(for: .milliseconds(100))
        #expect(rig.log.inputStatuses.count == 3)

        // "Allow control" is switched off while a key is held: it is released, and the client is told.
        sink.status = InputStatus(enabled: false, reason: .disabled, doubleClickMs: 400)
        let agent = try await within { try await rig.harness.agent.value }
        await agent.refreshInputStatus()
        try await eventually { [log = rig.log] in log.inputStatuses.last?.reason == .disabled }
        try await eventually { sink.events.count == 2 }
        #expect(sink.events.last == .key(.ansiB, down: false, isRepeat: false, flags: []))
        try await rig.finish()
    }

    @Test func absoluteMovesFollowTheVideoEpochAndDisplay() async throws {
        let sink = RecordingInputSink(
            layout: DisplayLayout(displays: [
                DisplayInfo(id: 1, bounds: CGRect(x: 0, y: 0, width: 1000, height: 800)),
                DisplayInfo(id: 7, bounds: CGRect(x: -2000, y: 0, width: 2000, height: 1000)),
            ]), cursor: CGPoint(x: 10, y: 10))
        var start = Samples.start
        start.displayID = 7
        let rig = try await Rig(sink: sink, video: start)
        try await rig.ready()
        // The fake source's first config has epoch 0 and the requested display.
        rig.client.sendInput(.moveAbsolute(epoch: 5, x: 0, y: 0))  // stale epoch: dropped
        rig.client.sendInput(.button(.left, down: true, clickCount: 1))
        rig.client.sendInput(.moveAbsolute(epoch: 0, x: 32768, y: 32768))
        rig.client.sendInput(.moveRelative(dx: 5000, dy: 0))  // confined to the streamed display
        rig.client.sendInput(.button(.left, down: false, clickCount: 1))
        try await eventually { sink.events.count == 4 }
        let points = sink.events.compactMap { event -> CGPoint? in
            if case .mouse(_, let point, _, _, _, _, _) = event { point } else { nil }
        }
        #expect(points[0] == CGPoint(x: 10, y: 10))
        #expect(abs(points[1].x - -1000) < 0.1 && abs(points[1].y - 500) < 0.1)
        #expect(points[2] == CGPoint(x: -0.5, y: points[1].y))
        try await eventually { [log = rig.log] in log.cursors.last?.ackSeq == rig.client.inputSeq }
        #expect(rig.log.cursors.last?.displayID == 7)
        #expect(rig.log.cursors.last?.onStreamedDisplay == true)
        try await rig.finish()
    }
}
