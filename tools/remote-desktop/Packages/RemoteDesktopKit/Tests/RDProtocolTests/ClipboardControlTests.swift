import Foundation
import Testing
@testable import RDProtocol

private let policy = ClipboardPolicy(push: true, limits: ClipboardLimits(maxImageBytes: 1 << 20))
private let status = ClipboardStatus(canRead: false, canWrite: true, reason: ClipboardStatus.reasonDenied)
private let request = ClipboardRequest(limits: .textOnly)
private let ack = ClipboardAck(sequence: 9, result: .applied, summary: ClipboardSummary(types: [1, 3], bytes: [12, 3400]))
private let messages: [ControlMessage] = [
    .clipboardPolicy(policy), .clipboardStatus(status), .clipboardRequest(request), .clipboardAck(ack),
]

@Suite struct ClipboardControlTests {
    @Test func roundTrips() throws {
        for message in messages {
            #expect(try ControlCodec.decode(try ControlCodec.encode(message)) == message)
        }
    }

    @Test func wireShapesArePinned() throws {
        func json(_ message: ControlMessage) throws -> String {
            String(decoding: try ControlCodec.encodeJSON(message), as: UTF8.self)
        }
        #expect(
            try json(.clipboardPolicy(policy))
                == #"{"body":{"limits":{"maxImageBytes":1048576,"maxRTFBytes":2097152,"maxTextBytes":1048576},"push":true},"type":"clipboardPolicy"}"#)
        #expect(
            try json(.clipboardStatus(status))
                == #"{"body":{"canRead":false,"canWrite":true,"reason":"denied"},"type":"clipboardStatus"}"#)
        #expect(
            try json(.clipboardRequest(request))
                == #"{"body":{"limits":{"maxImageBytes":0,"maxRTFBytes":0,"maxTextBytes":1048576}},"type":"clipboardRequest"}"#)
        #expect(
            try json(.clipboardAck(ack))
                == #"{"body":{"result":"applied","sequence":9,"summary":{"bytes":[12,3400],"types":[1,3]}},"type":"clipboardAck"}"#)
        #expect(
            try json(.clipboardAck(ClipboardAck(sequence: 0, result: .empty)))
                == #"{"body":{"result":"empty","sequence":0},"type":"clipboardAck"}"#)
    }

    @Test func aResultOrReasonAddedLaterStillDecodes() throws {
        let later = Data(#"{"type":"clipboardAck","body":{"sequence":3,"result":"quarantined","extra":1}}"#.utf8)
        #expect(try ControlCodec.decodeJSON(later) == .clipboardAck(ClipboardAck(sequence: 3, result: .init(rawValue: "quarantined"))))
        let status = Data(#"{"type":"clipboardStatus","body":{"canRead":true,"canWrite":false,"reason":"locked"}}"#.utf8)
        #expect(try ControlCodec.decodeJSON(status) == .clipboardStatus(ClipboardStatus(canRead: true, canWrite: false, reason: "locked")))
    }

    @Test func theClientHandshakeLeavesThemToTheSession() {
        var client = ClientHandshake()
        _ = client.start(hello: Samples.hello, request: Samples.start)
        _ = client.receive(.helloAck(Samples.ack))
        _ = client.receive(.videoConfig(Samples.config))
        let streaming = client.state
        #expect(client.receive(.clipboardStatus(status)).isEmpty)
        #expect(client.receive(.clipboardAck(ack)).isEmpty)
        #expect(client.state == streaming)

        // Before the ack too: they change nothing.
        var early = ClientHandshake()
        _ = early.start(hello: Samples.hello)
        #expect(early.receive(.clipboardStatus(status)).isEmpty)
        #expect(early.state == .awaitingAck)
    }

    @Test func anAgentMaySendNeitherPolicyNorRequest() {
        for message in [ControlMessage.clipboardPolicy(policy), .clipboardRequest(request)] {
            var client = ClientHandshake()
            _ = client.start(hello: Samples.hello)
            _ = client.receive(.helloAck(Samples.ack))
            #expect(client.receive(message) == [.fail(Reject(code: .protocolError, message: "agent sent a client-only message"))])
        }
    }

    @Test func theAgentHandshakeLeavesThemToTheSessionOnceTheViewerIsAccepted() {
        let configuration = AgentHandshake.Configuration(agentName: "Test Mac", capabilities: Samples.capabilities, sessionID: "s-1")
        for message in [ControlMessage.clipboardPolicy(policy), .clipboardRequest(request), .clipboardAck(ack)] {
            var agent = AgentHandshake(configuration: configuration)
            _ = agent.receive(.hello(Samples.hello))
            #expect(agent.receive(message).isEmpty)
            #expect(agent.state == .ready(version: 1))
            _ = agent.receive(.startVideo(Samples.start))
            _ = agent.videoStarted(Samples.config)
            #expect(agent.receive(message).isEmpty)
            #expect(agent.state == .streaming(version: 1, Samples.config))

            var early = AgentHandshake(configuration: configuration)
            let refusal = Reject(code: .protocolError, message: "clipboard message before hello")
            #expect(early.receive(message) == [.send(.reject(refusal)), .fail(refusal)])
        }
        var agent = AgentHandshake(configuration: configuration)
        _ = agent.receive(.hello(Samples.hello))
        let refusal = Reject(code: .protocolError, message: "client sent an agent-only message")
        #expect(agent.receive(.clipboardStatus(status)) == [.send(.reject(refusal)), .fail(refusal)])
    }
}
