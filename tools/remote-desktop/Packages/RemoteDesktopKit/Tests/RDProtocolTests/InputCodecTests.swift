import Foundation
import Testing
@testable import RDProtocol

@Suite struct InputCodecTests {
    static let events: [InputEvent] = [
        .moveRelative(dx: 1.5, dy: -2.25),
        .moveAbsolute(epoch: 3, x: 0, y: 65535),
        .button(.left, down: true, clickCount: 2),
        .button(MouseButton(rawValue: 4), down: false, clickCount: 1),
        .scroll(dx: 0, dy: 12.5, phase: .changed, momentum: .none, lineUnits: false),
        .scroll(dx: -3, dy: 1, phase: .none, momentum: .continue, lineUnits: true),
        .scroll(dx: 0, dy: 0, phase: .mayBegin, momentum: .end, lineUnits: false),
        .key(.ansiA, .down),
        .key(.command, .up),
        .key(KeyCode(0x1234), .repeat),
        .text("héllo 👋"),
        .text(""),
        .releaseAll,
    ]

    @Test func everyEventRoundTrips() throws {
        for (index, event) in Self.events.enumerated() {
            let seq = UInt32(index) &* 0x0101_0101 &+ 1
            let frame = InputCodec.encode(event, seq: seq)
            #expect(frame.kind == .input)
            let decoded = try #require(try InputCodec.decodeEvent(frame))
            #expect(decoded.seq == seq)
            #expect(decoded.event == event)
            #expect(try InputCodec.decodeReport(frame) == nil)
        }
    }

    @Test func cursorReportRoundTrips() throws {
        for (visible, streamed) in [(true, true), (true, false), (false, true), (false, false)] {
            let report = CursorReport(
                ackSeq: 0xDEAD_BEEF, displayID: 69_734_112, x: 100, y: 65535, visible: visible, onStreamedDisplay: streamed,
                shapeID: visible ? 0xBEEF : 0)
            let frame = InputCodec.encode(report)
            #expect(try InputCodec.decodeReport(frame) == report)
            #expect(try InputCodec.decodeEvent(frame) == nil)
        }
    }

    static let shape = CursorShape(
        id: 0x0102, width: 64, height: 48, hotX: 8, hotY: 9, pixelsPerPoint: 2, png: Data([0x89, 0x50, 0x4E, 0x47, 1, 2, 3]))

    @Test func cursorShapeRoundTripsWithExactBytes() throws {
        let frame = try InputCodec.encode(Self.shape)
        #expect(frame.kind == .input)
        #expect(
            frame.payload == [
                0x82, 0, 0, 0, 0,  // type, seq (unused)
                1, 2,  // shapeID
                0, 64, 0, 48,  // width, height
                0, 8, 0, 9,  // hot spot
                2,  // pixelsPerPoint
                0, 0, 0, 7,  // pngLength
                0x89, 0x50, 0x4E, 0x47, 1, 2, 3,
            ])
        #expect(try InputCodec.decodeShape(frame) == Self.shape)
        // The other decoders skip it, as an M3 client does with any type it doesn't know.
        #expect(try InputCodec.decodeEvent(frame) == nil)
        #expect(try InputCodec.decodeReport(frame) == nil)
        // And the shape decoder skips everything else.
        #expect(try InputCodec.decodeShape(InputCodec.encode(CursorReport(ackSeq: 1, displayID: 2, x: 3, y: 4))) == nil)
        #expect(try InputCodec.decodeShape(InputCodec.encode(.releaseAll, seq: 1)) == nil)

        // The largest shape fits the agent → client frame limit, and not the client → agent one.
        var large = Self.shape
        large.png = Data(repeating: 7, count: InputCodec.maxShapeBytes)
        let encoded = try InputCodec.encode(large)
        #expect(encoded.payload.count <= InputCodec.maxAgentPayloadSize)
        #expect(encoded.payload.count > InputCodec.maxPayloadSize)
        var decoder = FrameDecoder(maxPayloadSize: InputCodec.maxAgentPayloadSize)
        let frames = try decoder.append(encoded.encoded())
        #expect(try InputCodec.decodeShape(try #require(frames.first)) == large)
    }

    @Test func unsendableCursorShapesAreRejected() {
        func expectRejected(_ change: (inout CursorShape) -> Void) {
            var shape = Self.shape
            change(&shape)
            #expect(throws: InputCodecError.self) { try InputCodec.encode(shape) }
        }
        expectRejected { $0.id = 0 }
        expectRejected { $0.png = Data() }
        expectRejected { $0.png = Data(repeating: 0, count: InputCodec.maxShapeBytes + 1) }
        expectRejected { $0.width = 70_000 }
        expectRejected { $0.hotY = -1 }
        expectRejected { $0.pixelsPerPoint = 0 }
    }

    @Test func malformedCursorShapesThrow() throws {
        let full = try InputCodec.encode(Self.shape).payload
        for length in 0..<full.count {
            #expect(throws: InputCodecError.truncated) {
                try InputCodec.decodeShape(Frame(kind: .input, payload: Array(full.prefix(length))))
            }
        }
        // Trailing bytes are ignored.
        #expect(try InputCodec.decodeShape(Frame(kind: .input, payload: full + [9, 9])) == Self.shape)
        // A declared length over the limit is refused before anything is read.
        var oversize = Array(full.prefix(16))
        oversize += [0, 1, 0, 1]
        #expect(throws: InputCodecError.self) { try InputCodec.decodeShape(Frame(kind: .input, payload: oversize)) }
        var zeroID = full
        zeroID[5] = 0
        zeroID[6] = 0
        #expect(throws: InputCodecError.self) { try InputCodec.decodeShape(Frame(kind: .input, payload: zeroID)) }
        #expect(throws: InputCodecError.notInputFrame(rawKind: 0x01)) {
            try InputCodec.decodeShape(Frame(kind: .control, payload: full))
        }
    }

    /// What an M3 agent writes (no `shapeID`) and what an M3 client reads (it stops after the flags).
    @Test func cursorReportAcrossVersions() throws {
        let m3Bytes: [UInt8] = [0x81, 0, 0, 0, 5, 0x0A, 0x0B, 0x0C, 0x0D, 0, 1, 0, 2, 3]
        #expect(
            try InputCodec.decodeReport(Frame(kind: .input, payload: m3Bytes))
                == CursorReport(ackSeq: 5, displayID: 0x0A0B_0C0D, x: 1, y: 2, shapeID: 0))
        let m4 = InputCodec.encode(CursorReport(ackSeq: 5, displayID: 0x0A0B_0C0D, x: 1, y: 2, shapeID: 77)).payload
        #expect(Array(m4.prefix(m3Bytes.count)) == m3Bytes)
    }

    @Test func exactBytes() {
        func payload(_ event: InputEvent) -> [UInt8] { InputCodec.encode(event, seq: 0x0102_0304).payload }
        #expect(payload(.moveRelative(dx: 1, dy: -2)) == [0x01, 1, 2, 3, 4, 0x3F, 0x80, 0, 0, 0xC0, 0, 0, 0])
        #expect(payload(.moveAbsolute(epoch: 7, x: 0x1234, y: 0xFFFF)) == [0x02, 1, 2, 3, 4, 7, 0x12, 0x34, 0xFF, 0xFF])
        #expect(payload(.button(.right, down: true, clickCount: 2)) == [0x03, 1, 2, 3, 4, 1, 1, 2])
        #expect(
            payload(.scroll(dx: 0, dy: 1, phase: .ended, momentum: .begin, lineUnits: true))
                == [0x04, 1, 2, 3, 4, 0, 0, 0, 0, 0x3F, 0x80, 0, 0, 4, 1, 1])
        #expect(payload(.key(.return, .repeat)) == [0x05, 1, 2, 3, 4, 0x00, 0x24, 2])
        #expect(payload(.text("hi")) == [0x06, 1, 2, 3, 4, 0, 2, 0x68, 0x69])
        #expect(payload(.releaseAll) == [0x07, 1, 2, 3, 4])
        let report = CursorReport(ackSeq: 5, displayID: 0x0A0B_0C0D, x: 1, y: 2, visible: true, onStreamedDisplay: true)
        #expect(InputCodec.encode(report).payload == [0x81, 0, 0, 0, 5, 0x0A, 0x0B, 0x0C, 0x0D, 0, 1, 0, 2, 3, 0, 0])
        let shaped = CursorReport(ackSeq: 5, displayID: 0x0A0B_0C0D, x: 1, y: 2, visible: true, onStreamedDisplay: false, shapeID: 0x0102)
        #expect(InputCodec.encode(shaped).payload == [0x81, 0, 0, 0, 5, 0x0A, 0x0B, 0x0C, 0x0D, 0, 1, 0, 2, 1, 1, 2])
        // A pointer move is 18 bytes on the wire, as the design says.
        #expect(InputCodec.encode(.moveRelative(dx: 1, dy: 1), seq: 1).encoded().count == 18)
    }

    @Test func unknownTypeIsSkipped() throws {
        let frame = Frame(kind: .input, payload: [0x7F, 0, 0, 0, 1, 9, 9, 9])
        #expect(try InputCodec.decodeEvent(frame) == nil)
        #expect(try InputCodec.decodeReport(frame) == nil)
    }

    @Test func trailingBytesAreIgnored() throws {
        for event in Self.events {
            var frame = InputCodec.encode(event, seq: 9)
            frame.payload += [0xAA, 0xBB, 0xCC]
            #expect(try InputCodec.decodeEvent(frame)?.event == event)
        }
        var frame = InputCodec.encode(CursorReport(ackSeq: 1, displayID: 2, x: 3, y: 4))
        frame.payload += [1, 2]
        #expect(try InputCodec.decodeReport(frame) == CursorReport(ackSeq: 1, displayID: 2, x: 3, y: 4))
    }

    @Test func truncatedBodyThrows() {
        for event in Self.events {
            let full = InputCodec.encode(event, seq: 9).payload
            for length in 0..<full.count {
                // `releaseAll` and the empty frame aside, every prefix is too short.
                let frame = Frame(kind: .input, payload: Array(full.prefix(length)))
                #expect(throws: InputCodecError.truncated) { try InputCodec.decodeEvent(frame) }
            }
        }
        let report = InputCodec.encode(CursorReport(ackSeq: 1, displayID: 2, x: 3, y: 4)).payload
        // The M3 body ends after the flags; `shapeID` is optional, so only a shorter body is truncated.
        #expect(throws: InputCodecError.truncated) {
            try InputCodec.decodeReport(Frame(kind: .input, payload: Array(report.dropLast(3))))
        }
    }

    @Test func nonFiniteFloatIsRejected() {
        for bad in [Float.nan, .infinity, -.infinity] {
            var writer = ByteWriter()
            writer.write(UInt8(0x01))
            writer.write(UInt32(1))
            writer.write(bad.bitPattern)
            writer.write(Float(0).bitPattern)
            #expect(throws: InputCodecError.self) { try InputCodec.decodeEvent(Frame(kind: .input, payload: writer.bytes)) }
        }
        // The encoder never produces one.
        #expect(InputCodec.encode(.moveRelative(dx: .nan, dy: .infinity), seq: 1) == InputCodec.encode(.moveRelative(dx: 0, dy: 0), seq: 1))
    }

    @Test func oversizeTextIsRejectedAndClippedOnEncode() throws {
        var writer = ByteWriter()
        writer.write(UInt8(0x06))
        writer.write(UInt32(1))
        writer.write(UInt16(257))
        writer.write(contentsOf: [UInt8](repeating: 0x61, count: 257))
        #expect(throws: InputCodecError.self) { try InputCodec.decodeEvent(Frame(kind: .input, payload: writer.bytes)) }

        // 100 four-byte characters: 64 fit in 256 bytes, and no character is split.
        let long = String(repeating: "👋", count: 100)
        let decoded = try #require(try InputCodec.decodeEvent(InputCodec.encode(.text(long), seq: 1)))
        #expect(decoded.event == .text(String(repeating: "👋", count: 64)))
    }

    @Test func invalidValuesAreRejected() {
        #expect(throws: InputCodecError.self) {
            try InputCodec.decodeEvent(Frame(kind: .input, payload: [0x05, 0, 0, 0, 1, 0, 0, 9]))  // key action 9
        }
        #expect(throws: InputCodecError.self) {
            try InputCodec.decodeEvent(Frame(kind: .input, payload: [0x04, 0, 0, 0, 1, 0, 0, 0, 0, 0, 0, 0, 0, 3, 0, 0]))  // phase 3
        }
        #expect(throws: InputCodecError.self) {
            try InputCodec.decodeEvent(Frame(kind: .input, payload: [0x06, 0, 0, 0, 1, 0, 2, 0xC3, 0x28]))  // bad UTF-8
        }
        #expect(throws: InputCodecError.notInputFrame(rawKind: 0x01)) {
            try InputCodec.decodeEvent(Frame(kind: .control, payload: [0x07, 0, 0, 0, 1]))
        }
    }
}
