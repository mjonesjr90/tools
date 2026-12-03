import Testing
@testable import RDProtocol

@Suite struct FrameTests {
    @Test func roundTrip() throws {
        let frame = Frame(kind: .input, payload: [1, 2, 3, 255])
        var decoder = FrameDecoder()
        #expect(try decoder.append(frame.encoded()) == [frame])
        #expect(decoder.bufferedByteCount == 0)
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

    @Test func unknownKindIsYieldedAndSkippable() throws {
        let unknown = Frame(rawKind: 0xFF, payload: [9, 9])
        let known = Frame(kind: .control, payload: [1])
        var decoder = FrameDecoder()
        let decoded = try decoder.append(unknown.encoded() + known.encoded())
        #expect(decoded == [unknown, known])
        #expect(decoded[0].kind == nil)
        #expect(decoded[1].kind == .control)
    }

    @Test func rejectsPayloadOverAbsoluteCeiling() {
        var decoder = FrameDecoder(maxPayloadSize: .max)
        #expect(decoder.maxPayloadSize == Frame.maxPayloadSize)
        #expect(throws: FrameDecodingError.payloadTooLarge(0x7FFF_FFFF)) {
            try decoder.append([0x01, 0x7F, 0xFF, 0xFF, 0xFF])
        }
    }

    @Test func enforcesPerDecoderLimit() throws {
        var decoder = FrameDecoder(maxPayloadSize: 4)
        #expect(try decoder.append(Frame(kind: .control, payload: [1, 2, 3, 4]).encoded()).count == 1)
        #expect(throws: FrameDecodingError.payloadTooLarge(5)) {
            try decoder.append(Frame(kind: .control, payload: [1, 2, 3, 4, 5]).encoded())
        }
    }

    @Test func emptyPayload() throws {
        var decoder = FrameDecoder()
        #expect(try decoder.append([0x01, 0, 0, 0, 0]) == [Frame(kind: .control, payload: [])])
    }

    @Test func streamKindRawValuesAreStable() {
        #expect(StreamKind.control.rawValue == 0x01)
        #expect(StreamKind.video.rawValue == 0x02)
        #expect(StreamKind.input.rawValue == 0x03)
        #expect(StreamKind.clipboard.rawValue == 0x04)
        #expect(StreamKind.file.rawValue == 0x05)
        #expect(StreamKind.pairing.rawValue == 0x06)
        #expect(StreamKind(rawValue: 0x7F) == nil)
    }
}
