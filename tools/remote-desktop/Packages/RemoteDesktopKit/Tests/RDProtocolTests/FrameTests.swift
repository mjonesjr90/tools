import Testing
@testable import RDProtocol

@Suite struct FrameTests {
    @Test func roundTrip() throws {
        let frame = Frame(kind: .input, payload: [1, 2, 3, 255])
        var decoder = FrameDecoder()
        #expect(try decoder.append(frame.encoded()) == [frame])
    }

    @Test func headerIsBigEndian() {
        let bytes = Frame(kind: .control, payload: Array(repeating: 0, count: 258)).encoded()
        #expect(Array(bytes.prefix(5)) == [0x01, 0x00, 0x00, 0x01, 0x02])
    }

    @Test func decodesFramesSplitAcrossReads() throws {
        let frames = MessageKind.allCases.map { Frame(kind: $0, payload: Array(0..<$0.rawValue)) }
        let stream = frames.flatMap { $0.encoded() }
        var decoder = FrameDecoder()
        var decoded: [Frame] = []
        for byte in stream {
            decoded += try decoder.append([byte])
        }
        #expect(decoded == frames)
    }

    @Test func rejectsUnknownKind() {
        var decoder = FrameDecoder()
        #expect(throws: FrameDecodingError.unknownKind(0xFF)) {
            try decoder.append([0xFF, 0, 0, 0, 0])
        }
    }

    @Test func rejectsOversizedPayload() {
        var decoder = FrameDecoder()
        #expect(throws: FrameDecodingError.payloadTooLarge(0x7FFF_FFFF)) {
            try decoder.append([0x01, 0x7F, 0xFF, 0xFF, 0xFF])
        }
    }
}
