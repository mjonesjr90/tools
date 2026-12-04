import Foundation
import Testing
@testable import RDProtocol

// What an M5 build (commit da577a7, the phone on TestFlight build 202612040248 and the agent it
// talks to) makes of an M7 peer (docs/M7-DESIGN.md §3.5). The frozen list below is the set of
// message types that build decodes; do not update it when the real codec grows.

private let m5Types: Set<String> = [
    "hello", "helloAck", "reject", "startVideo", "videoConfig", "requestKeyframe", "stats", "ping", "pong", "bye",
    "inputStatus", "videoFailed", "stopVideo", "agentStats",
]

private struct M5Capabilities: Codable, Equatable {
    var videoCodecs: [String]
    var maxVideoWidth: Int
    var maxVideoHeight: Int
    var maxFps: Int
    var features: [String]
}

private struct M5Hello: Codable, Equatable {
    var minVersion: UInt16
    var maxVersion: UInt16
    var deviceName: String
    var deviceModel: String
    var appVersion: String
    var capabilities: M5Capabilities
}

private struct Envelope<Body: Codable>: Codable {
    var type: String
    var body: Body
}

private struct TypeOnly: Codable {
    var type: String
}

@Suite struct M5CompatibilityTests {
    @Test func theProtocolVersionIsStillOne() {
        #expect(protocolVersion == 1 && minSupportedProtocolVersion == 1)
    }

    @Test func anM5PeerReadsAnM7HelloAndSeesOneMoreFeature() throws {
        let hello = Hello(
            deviceName: "iPhone", deviceModel: "iPhone18,1", appVersion: "0.7",
            capabilities: Capabilities(
                videoCodecs: ["hevc", "h264"], maxVideoWidth: 2868, maxVideoHeight: 1320,
                features: ["input", Capabilities.cursorFeature, Capabilities.agentStatsFeature, Capabilities.clipboardFeature]))
        let decoded = try JSONDecoder().decode(Envelope<M5Hello>.self, from: try ControlCodec.encodeJSON(.hello(hello))).body
        #expect(decoded.minVersion == 1 && decoded.maxVersion == 1)
        #expect(decoded.capabilities.features.contains("clipboard"))
        #expect(Capabilities.clipboardFeature == "clipboard")
    }

    @Test func theFourClipboardMessagesAreUnknownTypesToAnM5Peer() throws {
        let messages: [ControlMessage] = [
            .clipboardPolicy(ClipboardPolicy(push: true)), .clipboardStatus(ClipboardStatus()),
            .clipboardRequest(ClipboardRequest()), .clipboardAck(ClipboardAck(sequence: 1, result: .applied)),
        ]
        for message in messages {
            // The envelope still parses, and the type is one an M5 build maps to `.unknown` and ignores.
            let type = try JSONDecoder().decode(TypeOnly.self, from: try ControlCodec.encodeJSON(message)).type
            #expect(!m5Types.contains(type))
        }
    }

    @Test func bothHandshakesIgnoreAnUnknownMessageInEveryState() {
        // This is the code path an M5 build takes for the clipboard messages; it has not changed.
        var client = ClientHandshake()
        _ = client.start(hello: Samples.hello, request: Samples.start)
        #expect(client.receive(.unknown(type: "clipboardStatus")).isEmpty)
        _ = client.receive(.helloAck(Samples.ack))
        #expect(client.receive(.unknown(type: "clipboardAck")).isEmpty)

        var agent = AgentHandshake(
            configuration: .init(agentName: "Test Mac", capabilities: Samples.capabilities, sessionID: "s-1"))
        #expect(agent.receive(.unknown(type: "clipboardPolicy")).isEmpty)
        _ = agent.receive(.hello(Samples.hello))
        #expect(agent.receive(.unknown(type: "clipboardRequest")).isEmpty)
        #expect(agent.state == .ready(version: 1))
    }

    @Test func theClipboardStreamKindKeepsItsReservedByte() {
        #expect(StreamKind.clipboard.rawValue == 0x04)
        #expect(MessageKind.clipboard.rawValue == 0x03)
    }
}
