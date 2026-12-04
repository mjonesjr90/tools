import Foundation
import Testing
@testable import RDProtocol

// Frozen copies of the control-message bodies as the M3 builds declare them (commit d408ba9).
// The installed M3 phone and an M3 agent decode with exactly these shapes, so they must keep
// decoding what an M4 peer sends. Do not update them when the real types change.

private struct M3Capabilities: Codable, Equatable {
    var videoCodecs: [String]
    var maxVideoWidth: Int
    var maxVideoHeight: Int
    var maxFps: Int
    var features: [String]
}

private struct M3Hello: Codable, Equatable {
    var minVersion: UInt16
    var maxVersion: UInt16
    var deviceName: String
    var deviceModel: String
    var appVersion: String
    var capabilities: M3Capabilities
}

private struct M3HelloAck: Codable, Equatable {
    var version: UInt16
    var agentName: String
    var capabilities: M3Capabilities
    var sessionID: String
}

private struct M3StartVideo: Codable, Equatable {
    var displayID: UInt32?
    var codec: String
    var maxWidth: Int
    var maxHeight: Int
    var fps: Int
}

private struct M3VideoConfig: Codable, Equatable {
    var streamID: UInt8
    var epoch: UInt8
    var codec: String
    var width: Int
    var height: Int
    var fps: Int
    var bitrate: Int
    var displayID: UInt32
}

private struct M3ClientStats: Codable, Equatable {
    var framesReceived: UInt64
    var framesDisplayed: UInt64
    var framesDropped: UInt64
    var keyframeRequests: UInt64
    var bytesReceived: UInt64
    var lastFrameID: UInt32
    var latencyMs: Double
    var rttMs: Double
}

private struct M3Bye: Codable, Equatable {
    var reason: String
}

/// The message types an M3 build knows; anything else it decodes as `.unknown` and ignores.
private let m3Types: Set<String> = [
    "hello", "helloAck", "reject", "startVideo", "videoConfig", "requestKeyframe", "stats", "ping", "pong", "bye",
    "inputStatus", "videoFailed",
]

private struct Envelope<Body: Codable>: Codable {
    var type: String
    var body: Body
}

private struct TypeOnly: Codable {
    var type: String
}

/// Decodes what an M4 build sends the way an M3 build would.
private func m3Decode<Body: Codable>(_ message: ControlMessage, as _: Body.Type) throws -> Body {
    try JSONDecoder().decode(Envelope<Body>.self, from: try ControlCodec.encodeJSON(message)).body
}

@Suite struct M3CompatibilityTests {
    // MARK: M3 reads M4

    @Test func m3AgentReadsAnM4Hello() throws {
        let hello = Hello(
            deviceName: "iPhone", deviceModel: "iPhone18,1", appVersion: "0.4",
            capabilities: Capabilities(
                videoCodecs: ["hevc", "h264"], maxVideoWidth: 2868, maxVideoHeight: 1320,
                features: ["input", Capabilities.cursorFeature, Capabilities.agentStatsFeature]))
        let decoded = try m3Decode(.hello(hello), as: M3Hello.self)
        #expect(decoded.minVersion == 1 && decoded.maxVersion == 1)
        #expect(decoded.capabilities.videoCodecs == ["hevc", "h264"])
        #expect(decoded.capabilities.features.contains("input"))
    }

    @Test func m3ClientReadsAnM4HelloAck() throws {
        let ack = HelloAck(
            version: 1, agentName: "Mac",
            capabilities: Capabilities(
                videoCodecs: ["hevc", "h264"], maxVideoWidth: 3840, maxVideoHeight: 2160,
                features: ["input", Capabilities.cursorFeature, Capabilities.stopVideoFeature]),
            sessionID: "s")
        let decoded = try m3Decode(.helloAck(ack), as: M3HelloAck.self)
        #expect(decoded.version == 1)
        #expect(decoded.capabilities.features.contains("input"))
    }

    @Test func m3AgentReadsAnM4StartVideo() throws {
        let request = StartVideo(codec: "hevc", maxWidth: 2868, maxHeight: 1320, fps: 60, cursor: "local", maxBitrate: 8_000_000)
        let decoded = try m3Decode(.startVideo(request), as: M3StartVideo.self)
        #expect(decoded == M3StartVideo(displayID: nil, codec: "hevc", maxWidth: 2868, maxHeight: 1320, fps: 60))
    }

    @Test func m3ClientReadsAnM4VideoConfig() throws {
        let config = VideoConfig(
            epoch: 3, width: 1526, height: 994, fps: 30, bitrate: 1_200_000, displayID: 1, displayWidthPoints: 1512,
            displayHeightPoints: 982, nativeWidth: 3024, nativeHeight: 1964, cursor: "video")
        let decoded = try m3Decode(.videoConfig(config), as: M3VideoConfig.self)
        #expect(
            decoded
                == M3VideoConfig(streamID: 1, epoch: 3, codec: "h264", width: 1526, height: 994, fps: 30, bitrate: 1_200_000, displayID: 1))
    }

    @Test func m3AgentReadsM4ClientStats() throws {
        let stats = ClientStats(framesReceived: 9, latencyMs: 40, rttMs: 12, network: "cellular", constrained: false)
        let decoded = try m3Decode(.stats(stats), as: M3ClientStats.self)
        #expect(decoded.framesReceived == 9 && decoded.latencyMs == 40 && decoded.rttMs == 12)
    }

    @Test func m3ReadsTheReplacedGoodbyeAsAnOrdinaryOne() throws {
        #expect(try m3Decode(.bye(Bye(reason: Bye.replaced)), as: M3Bye.self) == M3Bye(reason: "replaced"))
    }

    @Test func theNewMessageTypesAreUnknownToM3() throws {
        for message in [ControlMessage.stopVideo(StopVideo()), .agentStats(Samples.agentStats)] {
            let type = try JSONDecoder().decode(TypeOnly.self, from: try ControlCodec.encodeJSON(message)).type
            #expect(!m3Types.contains(type))
        }
        // And every type M3 knows is still spelled the same.
        for message in Samples.all {
            let type = try JSONDecoder().decode(TypeOnly.self, from: try ControlCodec.encodeJSON(message)).type
            #expect(m3Types.contains(type) || type == "stopVideo" || type == "agentStats")
        }
    }

    /// Without the M4 fields, an M4 build writes byte for byte what M3 wrote.
    @Test func m4WritesTheM3BytesWhenNothingNewIsSet() throws {
        func json(_ message: ControlMessage) throws -> String { String(decoding: try ControlCodec.encodeJSON(message), as: UTF8.self) }
        #expect(
            try json(.startVideo(StartVideo(displayID: 7, maxWidth: 1920, maxHeight: 1200, fps: 30)))
                == #"{"body":{"codec":"h264","displayID":7,"fps":30,"maxHeight":1200,"maxWidth":1920},"type":"startVideo"}"#)
        #expect(
            try json(.videoConfig(VideoConfig(width: 1920, height: 1200, fps: 30, bitrate: 8_000_000, displayID: 1)))
                == #"{"body":{"bitrate":8000000,"codec":"h264","displayID":1,"epoch":0,"fps":30,"height":1200,"streamID":1,"width":1920},"type":"videoConfig"}"#)
        #expect(
            try json(.stats(ClientStats(framesReceived: 1, latencyMs: 2, rttMs: 3)))
                == #"{"body":{"bytesReceived":0,"framesDisplayed":0,"framesDropped":0,"framesReceived":1,"keyframeRequests":0,"lastFrameID":0,"latencyMs":2,"rttMs":3},"type":"stats"}"#)
    }

    // MARK: M4 reads M3 (golden JSON as the M3 builds write it)

    @Test func m4ReadsM3Messages() throws {
        func decode(_ json: String) throws -> ControlMessage { try ControlCodec.decodeJSON(Data(json.utf8)) }

        let hello = try decode(
            #"{"body":{"appVersion":"0.3","capabilities":{"features":["input"],"maxFps":60,"maxVideoHeight":1320,"maxVideoWidth":2868,"videoCodecs":["h264"]},"deviceModel":"iPhone18,1","deviceName":"iPhone","maxVersion":1,"minVersion":1},"type":"hello"}"#)
        guard case .hello(let body) = hello else {
            Issue.record("expected hello")
            return
        }
        #expect(body.capabilities.videoCodecs == ["h264"])
        #expect(!body.capabilities.features.contains(Capabilities.cursorFeature))
        #expect(!body.capabilities.features.contains(Capabilities.agentStatsFeature))

        #expect(
            try decode(#"{"body":{"codec":"h264","fps":60,"maxHeight":1320,"maxWidth":2868},"type":"startVideo"}"#)
                == .startVideo(StartVideo(maxWidth: 2868, maxHeight: 1320, fps: 60)))
        #expect(
            try decode(
                #"{"body":{"bitrate":11000000,"codec":"h264","displayID":1,"epoch":0,"fps":60,"height":1326,"streamID":1,"width":2034},"type":"videoConfig"}"#)
                == .videoConfig(VideoConfig(width: 2034, height: 1326, fps: 60, bitrate: 11_000_000, displayID: 1)))
        #expect(
            try decode(
                #"{"body":{"bytesReceived":5,"framesDisplayed":4,"framesDropped":0,"framesReceived":4,"keyframeRequests":1,"lastFrameID":3,"latencyMs":41.5,"rttMs":12.25},"type":"stats"}"#)
                == .stats(
                    ClientStats(
                        framesReceived: 4, framesDisplayed: 4, keyframeRequests: 1, bytesReceived: 5, lastFrameID: 3,
                        latencyMs: 41.5, rttMs: 12.25)))
    }

    // MARK: Handshakes across the versions

    /// An M3 client: `["h264"]`, the M3 message order, none of the new features.
    @Test func m3ClientAgainstAnM4Agent() {
        let m3Hello = Hello(
            deviceName: "iPhone", deviceModel: "iPhone18,1", appVersion: "0.3",
            capabilities: Capabilities(maxVideoWidth: 2868, maxVideoHeight: 1320, features: ["input"]))
        var agent = AgentHandshake(
            configuration: .init(
                agentName: "Mac",
                capabilities: Capabilities(
                    videoCodecs: ["hevc", "h264"], maxVideoWidth: 3840, maxVideoHeight: 2160,
                    features: ["input", Capabilities.cursorFeature, Capabilities.stopVideoFeature]),
                sessionID: "s"))
        #expect(agent.receive(.hello(m3Hello)).count == 2)
        #expect(agent.receive(.startVideo(Samples.start)) == [.startVideo(Samples.start)])
        #expect(agent.videoStarted(Samples.config) == [.send(.videoConfig(Samples.config))])
        // The agent changes resolution by itself (a rate-control step): a new config, same state.
        var smaller = Samples.config
        smaller.epoch = 1
        smaller.width = 1440
        #expect(agent.videoStarted(smaller) == [.send(.videoConfig(smaller))])
        #expect(agent.state == .streaming(version: 1, smaller))
        #expect(
            negotiateCodec(
                requested: Samples.start.codec, client: m3Hello.capabilities.videoCodecs, agent: ["hevc", "h264"]) == "h264")
    }

    /// An M4 client against an M3 agent: no `stopVideo` feature, so the client never sends one,
    /// and the pipelined `startVideo` is handled after the hello like any other.
    @Test func m4ClientAgainstAnM3Agent() {
        let m3Ack = HelloAck(
            version: 1, agentName: "Mac", capabilities: Capabilities(maxVideoWidth: 3840, maxVideoHeight: 2160, features: ["input"]),
            sessionID: "s")
        var client = ClientHandshake()
        let request = StartVideo(codec: "hevc", maxWidth: 2868, maxHeight: 1320, cursor: "local")
        #expect(client.start(hello: Samples.hello, request: request) == [.send(.hello(Samples.hello)), .send(.startVideo(request))])
        #expect(client.receive(.helloAck(m3Ack)) == [.established(m3Ack)])
        // The M3 agent ignores `codec` and answers H.264; the client follows what arrives.
        #expect(client.receive(.videoConfig(Samples.config)) == [.configured(Samples.config)])
        #expect(client.stopVideo() == [])
        #expect(client.state == .streaming(m3Ack, Samples.config))
    }
}
