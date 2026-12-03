import Foundation
import RDInput
import RDProtocol
@_spi(Insecure) import RDSecurity
import RDTransport
import Testing
@testable import RDSession

/// The same sessions over real QUIC on 127.0.0.1, ephemeral port.
@Suite struct QUICSessionTests {
    @Test func handshakeAndRoundTripOverLoopbackQUIC() async throws {
        let identity = try Fixture.identity()
        let source = FakeVideoSource()
        let harness = try await Harness.start(listenOn: QUICTransport(tls: .insecure(identity: identity)), source: source)
        let client = ClientSession(
            transport: QUICTransport(tls: .insecure()), endpoint: harness.endpoint,
            configuration: Samples.client(video: Samples.start))
        let run = Task { await client.run() }

        var sawStreaming = false
        var roundTrip: RoundTrip?
        let events = client.events
        let observed: [ClientSession.Event] = try await within {
            var all: [ClientSession.Event] = []
            var streaming = false
            var measured = false
            for await event in events {
                all.append(event)
                if case .state(.streaming) = event { streaming = true }
                if case .roundTrip = event { measured = true }
                if streaming && measured { break }
            }
            return all
        }
        for event in observed {
            if case .state(.streaming) = event { sawStreaming = true }
            if case .roundTrip(let value) = event { roundTrip = value }
        }
        #expect(sawStreaming)
        let measured = try #require(roundTrip)
        // Loopback: well under a second, and both ends share a clock so the offset is tiny.
        #expect(measured.rttMs >= 0 && measured.rttMs < 1000)
        #expect(abs(measured.clockOffsetMicroseconds) < 1_000_000)
        #expect(await source.startRequests == [Samples.start])

        await client.stop()
        #expect(try await within { await run.value } == .stopped)
        let agentReason = try await within { try await harness.agentResult.value }
        // Over QUIC the goodbye can lose the race with the close; both outcomes are a clean end.
        #expect(agentReason == .peerSaidBye("stopped") || agentReason == .connectionLost)
        await harness.listener.stop()
    }

    @Test func aThousandInputEventsArriveInOrderOverLoopbackQUIC() async throws {
        let identity = try Fixture.identity()
        let sink = RecordingInputSink()
        let harness = try await Harness.start(
            listenOn: QUICTransport(tls: .insecure(identity: identity)), source: FakeVideoSource(), inputSink: sink)
        let client = ClientSession(
            transport: QUICTransport(tls: .insecure()), endpoint: harness.endpoint,
            configuration: Samples.client(hello: Samples.inputHello, video: Samples.start))
        let log = EventLog()
        Task { for await event in client.events { log.append(event) } }
        let run = Task { await client.run() }
        try await eventually { log.inputStatuses.last?.enabled == true && !log.cursors.isEmpty && log.isStreaming }

        // 500 key taps: 1,000 events that can never merge, sent as fast as the loop runs, with a
        // short pause now and then so that some go out alone and some in batches.
        let keys = KeyCode.allNamed.map(\.code).filter { !$0.isModifier && $0 != .capsLock }
        var expected: [InjectedEvent] = []
        for index in 0..<500 {
            let key = keys[index % keys.count]
            client.sendInput(.key(key, .down))
            client.sendInput(.key(key, .up))
            let flags = ModifierFlags.intrinsic(for: key)
            expected.append(.key(key, down: true, isRepeat: false, flags: flags))
            expected.append(.key(key, down: false, isRepeat: false, flags: flags))
            if index % 50 == 49 { try await Task.sleep(for: .milliseconds(2)) }
        }
        try await eventually { log.cursors.last?.ackSeq == 1000 }
        #expect(client.inputSeq == 1000)
        #expect(sink.events == expected)
        // Acknowledgements only ever move forward.
        let acks = log.cursors.map(\.ackSeq)
        #expect(zip(acks, acks.dropFirst()).allSatisfy { $0 <= $1 })

        await client.stop()
        _ = try await within { await run.value }
        _ = try await within { try await harness.agentResult.value }
        await harness.listener.stop()
    }

    @Test func busyRejectionArrivesOverLoopbackQUIC() async throws {
        let identity = try Fixture.identity()
        let harness = try await Harness.start(listenOn: QUICTransport(tls: .insecure(identity: identity)), busy: true)
        let client = ClientSession(
            transport: QUICTransport(tls: .insecure()), endpoint: harness.endpoint, configuration: Samples.client())
        let outcome1 = try await within { await client.run() }
        guard case .rejected(let reject) = outcome1 else {
            Issue.record("expected a rejection")
            return
        }
        #expect(reject.code == .busy)
        _ = try await within { try await harness.agentResult.value }
        await harness.listener.stop()
    }

    @Test func connectToNothingFailsWithinTheTimeout() async throws {
        let listener = try await QUICTransport(tls: .insecure(identity: try Fixture.identity())).listen(on: .loopback(port: 0))
        let port = listener.port
        await listener.stop()
        try await Task.sleep(for: .milliseconds(100))
        var options = QUICOptions()
        options.connectTimeout = .seconds(1)
        let client = ClientSession(
            transport: QUICTransport(tls: .insecure(), options: options), endpoint: Endpoint(host: "127.0.0.1", port: port),
            configuration: Samples.client())
        let outcome2 = try await within { await client.run() }
        guard case .connectFailed = outcome2 else {
            Issue.record("expected connectFailed")
            return
        }
    }
}
