import Foundation
import Testing
@testable import RDProtocol

@Suite struct PairingMessageTests {
    static let request = PairRequest(
        token: "AAECAwQFBgcICQoLDA0ODw", deviceName: "Test iPhone", deviceModel: "iPhone18,1", appVersion: "0.3")
    static let accepted = PairResult(
        ok: true, agentID: "2F0C7F4E-1111-2222-3333-444455556666", agentName: "Test Mac",
        addresses: ["100.101.102.103", "fd7a:115c:a1e0::1234"], hostName: "test-mac.example.ts.net")

    @Test(arguments: [
        PairingMessage.pairRequest(request), .pairResult(accepted), .pairResult(.refused(.badToken)),
        .pairResult(.refused(.tooManyAttempts)),
    ])
    func roundTripsThroughAFrame(message: PairingMessage) throws {
        let frame = try PairingCodec.encode(message)
        #expect(frame.kind == .control)
        #expect(frame.payload.count <= PairingCodec.maxPayloadSize)
        #expect(try PairingCodec.decode(frame) == message)
    }

    @Test func wireShapeIsPinned() throws {
        func json(_ message: PairingMessage) throws -> String {
            String(decoding: try PairingCodec.encode(message).payload, as: UTF8.self)
        }
        #expect(
            try json(.pairRequest(Self.request))
                == #"{"body":{"appVersion":"0.3","deviceModel":"iPhone18,1","deviceName":"Test iPhone","token":"AAECAwQFBgcICQoLDA0ODw"},"type":"pairRequest"}"#
        )
        #expect(try json(.pairResult(.refused(.expired))) == #"{"body":{"failure":"expired","ok":false},"type":"pairResult"}"#)
        #expect(
            try json(.pairResult(Self.accepted))
                == #"{"body":{"addresses":["100.101.102.103","fd7a:115c:a1e0::1234"],"agentID":"2F0C7F4E-1111-2222-3333-444455556666","agentName":"Test Mac","hostName":"test-mac.example.ts.net","ok":true},"type":"pairResult"}"#
        )
    }

    @Test func unknownTypesAndFailuresDecodeForwardCompatibly() throws {
        func decode(_ json: String) throws -> PairingMessage {
            try PairingCodec.decode(Frame(kind: .control, payload: Array(json.utf8)))
        }
        #expect(try decode(#"{"type":"pairConfirm","body":{"x":1}}"#) == .unknown(type: "pairConfirm"))
        #expect(try decode(#"{"type":"pairResult","body":{"ok":false,"failure":"somethingNew"}}"#) == .pairResult(.refused(.denied)))
        // Extra fields are ignored.
        #expect(try decode(#"{"type":"pairResult","body":{"ok":false,"failure":"full","later":true}}"#) == .pairResult(.refused(.full)))
    }

    @Test func refusesWhatIsNotAPairingMessage() {
        #expect(throws: ControlCodecError.self) { try PairingCodec.decode(Frame(kind: .input, payload: [1, 2])) }
        #expect(throws: ControlCodecError.self) { try PairingCodec.decode(Frame(kind: .control, payload: Array("nope".utf8))) }
        #expect(throws: ControlCodecError.self) {
            try PairingCodec.decode(Frame(kind: .control, payload: Array(#"{"type":"pairRequest","body":{}}"#.utf8)))
        }
        #expect(throws: ControlCodecError.cannotEncodeUnknown) { try PairingCodec.encode(.unknown(type: "x")) }
        let big = #"{"type":"pairRequest","body":{"token":"t","deviceName":""# + String(repeating: "x", count: 1024)
            + #"","deviceModel":"m","appVersion":"1"}}"#
        #expect(throws: ControlCodecError.self) { try PairingCodec.decode(Frame(kind: .control, payload: Array(big.utf8))) }
    }
}
