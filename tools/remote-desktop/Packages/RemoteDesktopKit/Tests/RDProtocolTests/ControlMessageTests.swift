import Foundation
import Testing
@testable import RDProtocol

enum Samples {
    static let capabilities = Capabilities(maxVideoWidth: 2868, maxVideoHeight: 1320, maxFps: 60, features: ["datagrams"])
    static let hello = Hello(deviceName: "Test iPhone", deviceModel: "iPhone18,1", appVersion: "0.1", capabilities: capabilities)
    static let ack = HelloAck(version: 1, agentName: "Test Mac", capabilities: capabilities, sessionID: "s-1")
    static let start = StartVideo(maxWidth: 1920, maxHeight: 1200, fps: 30)
    static let config = VideoConfig(width: 1920, height: 1200, fps: 30, bitrate: 8_000_000, displayID: 1)

    static let all: [ControlMessage] = [
        .hello(hello),
        .helloAck(ack),
        .reject(Reject(code: .busy, message: "another viewer is connected")),
        .startVideo(start),
        .startVideo(StartVideo(displayID: 7, maxWidth: 10, maxHeight: 20)),
        .videoConfig(config),
        .requestKeyframe(RequestKeyframe(reason: .gap)),
        .stats(ClientStats(framesReceived: 10, bytesReceived: .max, lastFrameID: 9, latencyMs: 41.5, rttMs: 12.25)),
        .ping(Ping(id: 3, sentAt: 1_000_000)),
        .pong(Pong(id: 3, sentAt: 1_000_000, receivedAt: .max)),
        .bye(Bye(reason: "user")),
        .inputStatus(InputStatus(enabled: true)),
        .inputStatus(InputStatus(enabled: false, reason: .accessibilityDenied, secureInput: true, locked: false, doubleClickMs: 500)),
        .videoFailed(VideoFailed(code: .permissionDenied, message: "Screen Recording is off")),
        // M4
        .startVideo(StartVideo(codec: "hevc", maxWidth: 10, maxHeight: 20, cursor: StartVideo.cursorLocal, maxBitrate: 8_000_000)),
        .videoConfig(
            VideoConfig(
                epoch: 2, codec: "hevc", width: 2034, height: 1326, fps: 60, bitrate: 4_000_000, displayID: 1,
                displayWidthPoints: 1512, displayHeightPoints: 982, nativeWidth: 3024, nativeHeight: 1964, cursor: "local")),
        .stats(ClientStats(framesReceived: 1, network: "cellular", constrained: true)),
        .stopVideo(StopVideo()),
        .agentStats(agentStats),
        .agentStats(AgentStats(targetBitrate: 1, targetFps: 30)),
        .bye(Bye(reason: Bye.replaced)),
    ]

    static let agentStats = AgentStats(
        targetBitrate: 6_000_000, sentBitrate: 3_100_000, encodedFps: 59.5, targetFps: 60, framesSkipped: 12,
        framesDroppedByEncoder: 1, sendDelayMs: 4.5, scale: 0.75, path: .relay, relayRegion: "nyc", state: "steady",
        transportRttMs: 38.5, retransmitPercent: 0.25)
}

@Suite struct ControlMessageTests {
    @Test(arguments: Samples.all)
    func roundTripsThroughAFrame(message: ControlMessage) throws {
        let frame = try ControlCodec.encode(message)
        #expect(frame.kind == .control)
        #expect(try ControlCodec.decode(frame) == message)
    }

    @Test func wireShapeIsPinned() throws {
        let json = String(decoding: try ControlCodec.encodeJSON(.ping(Ping(id: 7, sentAt: 42))), as: UTF8.self)
        #expect(json == #"{"body":{"id":7,"sentAt":42},"type":"ping"}"#)

        let start = String(decoding: try ControlCodec.encodeJSON(.startVideo(Samples.start)), as: UTF8.self)
        #expect(start == #"{"body":{"codec":"h264","fps":30,"maxHeight":1200,"maxWidth":1920},"type":"startVideo"}"#)
    }

    @Test func unknownTypeDecodesToUnknown() throws {
        let data = Data(#"{"type":"teleport","body":{"x":1}}"#.utf8)
        #expect(try ControlCodec.decodeJSON(data) == .unknown(type: "teleport"))
        // A body is not required for a type we don't know.
        #expect(try ControlCodec.decodeJSON(Data(#"{"type":"teleport"}"#.utf8)) == .unknown(type: "teleport"))
    }

    @Test func unknownKeysAreIgnored() throws {
        let data = Data(#"{"type":"ping","body":{"id":1,"sentAt":2,"future":[1,2,3]},"extra":true}"#.utf8)
        #expect(try ControlCodec.decodeJSON(data) == .ping(Ping(id: 1, sentAt: 2)))
    }

    @Test func unknownRejectCodeAndKeyframeReasonStillDecode() throws {
        let reject = Data(#"{"type":"reject","body":{"code":"maintenance","message":""}}"#.utf8)
        #expect(try ControlCodec.decodeJSON(reject) == .reject(Reject(code: .init(rawValue: "maintenance"))))
        let keyframe = Data(#"{"type":"requestKeyframe","body":{"streamID":1,"reason":"whim"}}"#.utf8)
        #expect(try ControlCodec.decodeJSON(keyframe) == .requestKeyframe(RequestKeyframe(reason: .init(rawValue: "whim"))))
    }

    @Test func inputStatusAndVideoFailedWireShape() throws {
        let minimal = String(decoding: try ControlCodec.encodeJSON(.inputStatus(InputStatus(enabled: true))), as: UTF8.self)
        #expect(minimal == #"{"body":{"enabled":true},"type":"inputStatus"}"#)
        let full = InputStatus(enabled: false, reason: .disabled, secureInput: false, locked: true, doubleClickMs: 350)
        let json = String(decoding: try ControlCodec.encodeJSON(.inputStatus(full)), as: UTF8.self)
        #expect(json == #"{"body":{"doubleClickMs":350,"enabled":false,"locked":true,"reason":"disabled","secureInput":false},"type":"inputStatus"}"#)
        let failed = String(decoding: try ControlCodec.encodeJSON(.videoFailed(VideoFailed(code: .noSource, message: "m"))), as: UTF8.self)
        #expect(failed == #"{"body":{"code":"noSource","message":"m"},"type":"videoFailed"}"#)

        // Reasons and codes from a newer agent still decode.
        let future = Data(#"{"type":"inputStatus","body":{"enabled":false,"reason":"parentalControls","extra":1}}"#.utf8)
        #expect(try ControlCodec.decodeJSON(future) == .inputStatus(InputStatus(enabled: false, reason: .init(rawValue: "parentalControls"))))
        let code = Data(#"{"type":"videoFailed","body":{"code":"asleep","message":""}}"#.utf8)
        #expect(try ControlCodec.decodeJSON(code) == .videoFailed(VideoFailed(code: .init(rawValue: "asleep"))))
    }

    @Test func m4WireShapes() throws {
        func json(_ message: ControlMessage) throws -> String { String(decoding: try ControlCodec.encodeJSON(message), as: UTF8.self) }
        #expect(try json(.stopVideo(StopVideo())) == #"{"body":{"streamID":1},"type":"stopVideo"}"#)
        #expect(
            try json(.agentStats(Samples.agentStats))
                == #"{"body":{"encodedFps":59.5,"framesDroppedByEncoder":1,"framesSkipped":12,"path":"relay","relayRegion":"nyc","retransmitPercent":0.25,"scale":0.75,"sendDelayMs":4.5,"sentBitrate":3100000,"state":"steady","targetBitrate":6000000,"targetFps":60,"transportRttMs":38.5},"type":"agentStats"}"#)
        // A path from a newer agent still decodes.
        let future = Data(
            #"{"type":"agentStats","body":{"encodedFps":0,"framesDroppedByEncoder":0,"framesSkipped":0,"path":"satellite","scale":1,"sendDelayMs":0,"sentBitrate":0,"state":"x","targetBitrate":1,"targetFps":30}}"#
                .utf8)
        guard case .agentStats(let stats) = try ControlCodec.decodeJSON(future) else {
            Issue.record("expected agentStats")
            return
        }
        #expect(stats.path == AgentStats.Path(rawValue: "satellite"))
        #expect(stats.relayRegion == nil && stats.transportRttMs == nil)
    }

    @Test func codecNegotiation() {
        // An M3 client against any agent.
        #expect(negotiateCodec(requested: "h264", client: ["h264"], agent: ["hevc", "h264"]) == "h264")
        // M4 both sides.
        #expect(negotiateCodec(requested: "hevc", client: ["hevc", "h264"], agent: ["hevc", "h264"]) == "hevc")
        // The "H.264 only" switch: the request wins over the client's order.
        #expect(negotiateCodec(requested: "h264", client: ["hevc", "h264"], agent: ["hevc", "h264"]) == "h264")
        // The agent cannot encode HEVC.
        #expect(negotiateCodec(requested: "hevc", client: ["hevc", "h264"], agent: ["h264"]) == "h264")
        // A request the client does not list itself is not honoured; its list decides.
        #expect(negotiateCodec(requested: "hevc", client: ["h264"], agent: ["hevc", "h264"]) == "h264")
        #expect(negotiateCodec(requested: "av1", client: ["av1", "hevc"], agent: ["hevc", "h264"]) == "hevc")
        // Nothing in common: H.264, which every build since M1 has.
        #expect(negotiateCodec(requested: "av1", client: ["av1"], agent: ["hevc"]) == "h264")
        #expect(negotiateCodec(requested: "", client: [], agent: []) == "h264")
    }

    @Test func malformedInputThrows() {
        for text in ["", "not json", "[]", #"{"body":{}}"#, #"{"type":"ping","body":{"id":"x"}}"#, #"{"type":"hello"}"#] {
            #expect(throws: ControlCodecError.self) { try ControlCodec.decodeJSON(Data(text.utf8)) }
        }
    }

    @Test func rejectsNonControlFrames() {
        #expect(throws: ControlCodecError.notControlFrame(rawKind: MessageKind.input.rawValue)) {
            try ControlCodec.decode(Frame(kind: .input, payload: []))
        }
    }

    @Test func unknownCannotBeEncoded() {
        #expect(throws: ControlCodecError.cannotEncodeUnknown) {
            try ControlCodec.encode(.unknown(type: "x"))
        }
    }

    @Test func everySampleFitsTheControlFrameLimit() throws {
        for message in Samples.all {
            #expect(try ControlCodec.encode(message).payload.count < FrameDecoder.defaultMaxPayloadSize)
        }
    }
}
