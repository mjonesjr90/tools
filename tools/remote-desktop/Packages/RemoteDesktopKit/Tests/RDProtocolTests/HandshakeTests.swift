import Testing
@testable import RDProtocol

private let agentConfig = AgentHandshake.Configuration(
    agentName: "Test Mac", capabilities: Samples.capabilities, sessionID: "s-1")

@Suite struct VersionNegotiationTests {
    @Test func picksHighestCommonVersion() {
        #expect(negotiateVersion(localMin: 1, localMax: 3, remoteMin: 2, remoteMax: 5) == 3)
        #expect(negotiateVersion(localMin: 1, localMax: 5, remoteMin: 1, remoteMax: 2) == 2)
        #expect(negotiateVersion(localMin: 1, localMax: 1, remoteMin: 1, remoteMax: 1) == 1)
    }

    @Test func noOverlapOrInvertedRange() {
        #expect(negotiateVersion(localMin: 3, localMax: 4, remoteMin: 1, remoteMax: 2) == nil)
        #expect(negotiateVersion(localMin: 1, localMax: 2, remoteMin: 3, remoteMax: 4) == nil)
        #expect(negotiateVersion(localMin: 2, localMax: 1, remoteMin: 1, remoteMax: 2) == nil)
    }
}

@Suite struct ClientHandshakeTests {
    @Test func happyPathWithVideo() {
        var client = ClientHandshake()
        #expect(client.start(hello: Samples.hello, request: Samples.start) == [.send(.hello(Samples.hello))])
        #expect(client.state == .awaitingAck)
        #expect(client.isWaiting)

        #expect(client.receive(.helloAck(Samples.ack)) == [.established(Samples.ack), .send(.startVideo(Samples.start))])
        #expect(client.state == .awaitingConfig(Samples.ack))

        #expect(client.receive(.videoConfig(Samples.config)) == [.configured(Samples.config)])
        #expect(client.state == .streaming(Samples.ack, Samples.config))
        #expect(!client.isWaiting)
    }

    @Test func controlOnlyThenVideoLater() {
        var client = ClientHandshake()
        _ = client.start(hello: Samples.hello)
        #expect(client.receive(.helloAck(Samples.ack)) == [.established(Samples.ack)])
        #expect(client.state == .ready(Samples.ack))
        #expect(!client.isWaiting)

        #expect(client.requestVideo(Samples.start) == [.send(.startVideo(Samples.start))])
        #expect(client.state == .awaitingConfig(Samples.ack))
    }

    @Test func requestVideoBeforeAckIsDeferred() {
        var client = ClientHandshake()
        _ = client.start(hello: Samples.hello)
        #expect(client.requestVideo(Samples.start) == [])
        #expect(client.receive(.helloAck(Samples.ack)) == [.established(Samples.ack), .send(.startVideo(Samples.start))])
    }

    @Test func newEpochWhileStreaming() {
        var client = ClientHandshake()
        _ = client.start(hello: Samples.hello, request: Samples.start)
        _ = client.receive(.helloAck(Samples.ack))
        _ = client.receive(.videoConfig(Samples.config))
        var next = Samples.config
        next.epoch = 1
        next.width = 1280
        #expect(client.receive(.videoConfig(next)) == [.configured(next)])
        #expect(client.state == .streaming(Samples.ack, next))
    }

    @Test func rejectFailsWithTheAgentsCode() {
        var client = ClientHandshake()
        _ = client.start(hello: Samples.hello)
        let reject = Reject(code: .busy, message: "busy")
        #expect(client.receive(.reject(reject)) == [.fail(reject)])
        #expect(client.state == .failed(.busy))
        // Nothing happens after failure.
        #expect(client.receive(.helloAck(Samples.ack)) == [])
        #expect(client.requestVideo(Samples.start) == [])
    }

    @Test func ackWithVersionOutsideOurRangeFails() {
        var client = ClientHandshake()
        _ = client.start(hello: Samples.hello)
        var ack = Samples.ack
        ack.version = 9
        #expect(client.receive(.helloAck(ack)).last == .fail(Reject(code: .versionMismatch, message: "agent chose version 9")))
        #expect(client.state == .failed(.versionMismatch))
    }

    @Test func messagesInTheWrongStateAreProtocolErrors() {
        var early = ClientHandshake()
        _ = early.start(hello: Samples.hello)
        #expect(early.receive(.videoConfig(Samples.config)).count == 1)
        #expect(early.state == .failed(.protocolError))

        var duplicate = ClientHandshake()
        _ = duplicate.start(hello: Samples.hello)
        _ = duplicate.receive(.helloAck(Samples.ack))
        _ = duplicate.receive(.helloAck(Samples.ack))
        #expect(duplicate.state == .failed(.protocolError))

        var wrongDirection = ClientHandshake()
        _ = wrongDirection.start(hello: Samples.hello)
        _ = wrongDirection.receive(.hello(Samples.hello))
        #expect(wrongDirection.state == .failed(.protocolError))
    }

    @Test func housekeepingAndUnknownMessagesAreIgnoredInEveryState() {
        let ignored: [ControlMessage] = [
            .ping(Ping(id: 1, sentAt: 1)), .pong(Pong(id: 1, sentAt: 1, receivedAt: 2)), .bye(Bye()), .unknown(type: "x"),
        ]
        var client = ClientHandshake()
        func check(_ client: inout ClientHandshake) {
            let before = client.state
            for message in ignored { #expect(client.receive(message) == []) }
            #expect(client.state == before)
        }
        check(&client)
        _ = client.start(hello: Samples.hello, request: Samples.start)
        check(&client)
        _ = client.receive(.helloAck(Samples.ack))
        check(&client)
        _ = client.receive(.videoConfig(Samples.config))
        check(&client)
    }

    @Test func videoFailedReturnsToReadyAndAllowsARetry() {
        let failure = VideoFailed(code: .permissionDenied, message: "Screen Recording is off")
        var client = ClientHandshake()
        _ = client.start(hello: Samples.hello, request: Samples.start)
        _ = client.receive(.helloAck(Samples.ack))
        #expect(client.isWaiting)
        #expect(client.receive(.videoFailed(failure)) == [.videoFailed(failure)])
        #expect(client.state == .ready(Samples.ack))
        #expect(!client.isWaiting)
        #expect(client.timedOut() == [])

        #expect(client.requestVideo(Samples.start) == [.send(.startVideo(Samples.start))])
        #expect(client.state == .awaitingConfig(Samples.ack))
        #expect(client.receive(.videoConfig(Samples.config)) == [.configured(Samples.config)])

        // A failed reconfiguration while streaming also drops back to ready; a repeat changes nothing.
        _ = client.requestVideo(Samples.start)
        #expect(client.receive(.videoFailed(failure)) == [.videoFailed(failure)])
        #expect(client.state == .ready(Samples.ack))
        #expect(client.receive(.videoFailed(failure)) == [.videoFailed(failure)])
        #expect(client.state == .ready(Samples.ack))
    }

    @Test func videoFailedBeforeTheAckIsAProtocolError() {
        var client = ClientHandshake()
        _ = client.start(hello: Samples.hello)
        #expect(client.receive(.videoFailed(VideoFailed(code: .other))).count == 1)
        #expect(client.state == .failed(.protocolError))
    }

    @Test func inputStatusIsNotPartOfTheHandshake() {
        var client = ClientHandshake()
        #expect(client.receive(.inputStatus(InputStatus(enabled: true))) == [])
        _ = client.start(hello: Samples.hello, request: Samples.start)
        #expect(client.receive(.inputStatus(InputStatus(enabled: false, reason: .disabled))) == [])
        #expect(client.state == .awaitingAck)
    }

    @Test func timeoutOnlyMattersWhileWaiting() {
        var client = ClientHandshake()
        #expect(client.timedOut() == [])
        _ = client.start(hello: Samples.hello)
        #expect(client.timedOut().count == 1)
        #expect(client.state == .failed(.timeout))

        var ready = ClientHandshake()
        _ = ready.start(hello: Samples.hello)
        _ = ready.receive(.helloAck(Samples.ack))
        #expect(ready.timedOut() == [])
        #expect(ready.state == .ready(Samples.ack))
    }

    @Test func startTwiceDoesNothing() {
        var client = ClientHandshake()
        _ = client.start(hello: Samples.hello)
        #expect(client.start(hello: Samples.hello) == [])
    }
}

@Suite struct AgentHandshakeTests {
    @Test func happyPath() {
        var agent = AgentHandshake(configuration: agentConfig)
        #expect(agent.receive(.hello(Samples.hello)) == [.send(.helloAck(Samples.ack)), .established(Samples.hello, version: 1)])
        #expect(agent.state == .ready(version: 1))

        #expect(agent.receive(.startVideo(Samples.start)) == [.startVideo(Samples.start)])
        #expect(agent.state == .startingVideo(version: 1))

        #expect(agent.videoStarted(Samples.config) == [.send(.videoConfig(Samples.config))])
        #expect(agent.state == .streaming(version: 1, Samples.config))

        let keyframe = RequestKeyframe(reason: .gap)
        #expect(agent.receive(.requestKeyframe(keyframe)) == [.forceKeyframe(keyframe)])
        let stats = ClientStats(framesReceived: 1)
        #expect(agent.receive(.stats(stats)) == [.stats(stats)])
    }

    @Test func versionMismatchIsRejected() {
        var agent = AgentHandshake(configuration: agentConfig)
        var hello = Samples.hello
        hello.minVersion = 2
        hello.maxVersion = 3
        let actions = agent.receive(.hello(hello))
        #expect(agent.state == .failed(.versionMismatch))
        guard case .send(.reject(let reject)) = actions.first else {
            Issue.record("expected a reject to be sent, got \(actions)")
            return
        }
        #expect(reject.code == .versionMismatch)
        #expect(actions.last == .fail(reject))
    }

    @Test func secondViewerIsBusy() {
        var agent = AgentHandshake(configuration: agentConfig)
        let actions = agent.receive(.hello(Samples.hello), busy: true)
        #expect(agent.state == .failed(.busy))
        #expect(actions.count == 2)
    }

    @Test func duplicateHelloIsAProtocolError() {
        var agent = AgentHandshake(configuration: agentConfig)
        _ = agent.receive(.hello(Samples.hello))
        _ = agent.receive(.hello(Samples.hello))
        #expect(agent.state == .failed(.protocolError))
        // Nothing happens after failure.
        #expect(agent.receive(.startVideo(Samples.start)) == [])
    }

    @Test(arguments: [
        ControlMessage.startVideo(Samples.start),
        .requestKeyframe(RequestKeyframe(reason: .start)),
        .stats(ClientStats()),
        .helloAck(Samples.ack),
        .videoConfig(Samples.config),
        .reject(Reject(code: .busy)),
    ])
    func anythingButHelloFirstIsAProtocolError(message: ControlMessage) {
        var agent = AgentHandshake(configuration: agentConfig)
        _ = agent.receive(message)
        #expect(agent.state == .failed(.protocolError))
    }

    @Test func keyframeRequestBeforeVideoIsIgnored() {
        var agent = AgentHandshake(configuration: agentConfig)
        _ = agent.receive(.hello(Samples.hello))
        #expect(agent.receive(.requestKeyframe(RequestKeyframe(reason: .start))) == [])
        #expect(agent.state == .ready(version: 1))
    }

    @Test func reconfigureWhileStreamingAndFailedStart() {
        var agent = AgentHandshake(configuration: agentConfig)
        _ = agent.receive(.hello(Samples.hello))
        _ = agent.receive(.startVideo(Samples.start))
        _ = agent.videoStarted(Samples.config)

        var smaller = Samples.start
        smaller.maxWidth = 1280
        #expect(agent.receive(.startVideo(smaller)) == [.startVideo(smaller)])
        #expect(agent.state == .startingVideo(version: 1))
        let failure = VideoFailed(code: .permissionDenied, message: "no")
        #expect(agent.videoFailed(failure) == [.send(.videoFailed(failure))])
        #expect(agent.state == .ready(version: 1))
        // Only a start in progress can fail.
        #expect(agent.videoFailed(failure) == [])
        // The client may ask again.
        #expect(agent.receive(.startVideo(smaller)) == [.startVideo(smaller)])
        #expect(agent.videoStarted(Samples.config) == [.send(.videoConfig(Samples.config))])
    }

    @Test func agentOnlyMessagesFromTheClientAreProtocolErrors() {
        for message in [ControlMessage.inputStatus(InputStatus(enabled: true)), .videoFailed(VideoFailed(code: .other))] {
            var agent = AgentHandshake(configuration: agentConfig)
            _ = agent.receive(.hello(Samples.hello))
            #expect(agent.receive(message).count == 2)
            #expect(agent.state == .failed(.protocolError))
        }
    }

    @Test func housekeepingAndUnknownMessagesAreIgnoredInEveryState() {
        let ignored: [ControlMessage] = [
            .ping(Ping(id: 1, sentAt: 1)), .pong(Pong(id: 1, sentAt: 1, receivedAt: 2)), .bye(Bye()), .unknown(type: "x"),
        ]
        var agent = AgentHandshake(configuration: agentConfig)
        func check(_ agent: inout AgentHandshake) {
            let before = agent.state
            for message in ignored { #expect(agent.receive(message) == []) }
            #expect(agent.state == before)
        }
        check(&agent)
        _ = agent.receive(.hello(Samples.hello))
        check(&agent)
        _ = agent.receive(.startVideo(Samples.start))
        check(&agent)
        _ = agent.videoStarted(Samples.config)
        check(&agent)
    }

    @Test func timeoutOnlyBeforeHello() {
        var agent = AgentHandshake(configuration: agentConfig)
        let actions = agent.timedOut()
        #expect(actions == [.fail(Reject(code: .timeout, message: "no hello received"))])
        #expect(agent.state == .failed(.timeout))

        var ready = AgentHandshake(configuration: agentConfig)
        _ = ready.receive(.hello(Samples.hello))
        #expect(ready.timedOut() == [])
    }

    @Test func clientAndAgentMachinesAgreeEndToEnd() {
        var client = ClientHandshake()
        var agent = AgentHandshake(configuration: agentConfig)
        var toAgent: [ControlMessage] = []
        var toClient: [ControlMessage] = []
        func sends(_ actions: [ClientHandshake.Action]) -> [ControlMessage] {
            actions.compactMap { if case .send(let message) = $0 { message } else { nil } }
        }
        toAgent += sends(client.start(hello: Samples.hello, request: Samples.start))
        for _ in 0..<4 {
            for message in toAgent {
                for action in agent.receive(message) {
                    switch action {
                    case .send(let reply): toClient.append(reply)
                    case .startVideo:
                        for case .send(let reply) in agent.videoStarted(Samples.config) { toClient.append(reply) }
                    default: break
                    }
                }
            }
            toAgent = []
            for message in toClient { toAgent += sends(client.receive(message)) }
            toClient = []
        }
        #expect(client.state == .streaming(Samples.ack, Samples.config))
        #expect(agent.state == .streaming(version: 1, Samples.config))
    }
}
