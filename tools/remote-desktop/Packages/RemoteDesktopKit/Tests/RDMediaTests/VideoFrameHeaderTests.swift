import Foundation
import Testing
@testable import RDMedia

/// A small deterministic generator so a failing fuzz case can be reproduced from its seed.
struct SplitMix64: RandomNumberGenerator {
    var state: UInt64
    init(seed: UInt64) { state = seed }
    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
}

enum Frames {
    static func make(
        _ frameID: UInt32, keyframe: Bool = false, payload: Data = Data([0, 0, 0, 2, 0x41, 0x9A])
    ) -> EncodedFrame {
        EncodedFrame(
            streamID: 1, epoch: 0, frameID: frameID,
            captureTimestamp: MediaTimestamp(microseconds: 1_000_000 + UInt64(frameID) * 16_667),
            isKeyframe: keyframe, parameterSets: keyframe ? [Data([0x67, 1, 2, 3]), Data([0x68, 4])] : [],
            payload: payload)
    }
}

@Suite struct VideoFrameHeaderTests {
    @Test func goldenBytesForAKeyframe() throws {
        let frame = EncodedFrame(
            streamID: 2, epoch: 3, frameID: 0x0102_0304, captureTimestamp: MediaTimestamp(microseconds: 0x1122_3344_5566_7788),
            isKeyframe: true, parameterSets: [Data([0x67, 0xAA]), Data([0x68])], payload: Data([0, 0, 0, 1, 0x65]))
        let bytes = Array(try VideoFrameCoding.encode(frame))
        #expect(bytes == [
            24,  // headerSize
            0b11,  // keyframe | hasParameterSets
            2, 3,  // streamID, epoch
            1, 2, 3, 4,  // frameID
            0x11, 0x22, 0x33, 0x44, 0x55, 0x66, 0x77, 0x88,  // captureTimestamp
            0, 8,  // parameterSetsLength
            0, 0,  // reserved
            0, 0, 0, 5,  // payloadLength
            2, 0, 2, 0x67, 0xAA, 0, 1, 0x68,  // parameter sets
            0, 0, 0, 1, 0x65,  // payload
        ])
    }

    @Test func codecBitsRoundTrip() throws {
        for codec in VideoCodec.allCases {
            for keyframe in [true, false] {
                var frame = Frames.make(9, keyframe: keyframe)
                frame.codec = codec
                if codec == .hevc, keyframe { frame.parameterSets = [Data([0x40, 1]), Data([0x42, 1]), Data([0x44, 1])] }
                let bytes = try VideoFrameCoding.encode(frame)
                #expect(try VideoFrameCoding.decode(bytes) == frame)
                let flags = try VideoFrameHeader(parsing: bytes).flags
                #expect(flags.codec == codec)
                #expect(flags.contains(.keyframe) == keyframe)
            }
        }
        #expect(VideoFrameHeader.Flags(codec: .h264).rawValue == 0)
        #expect(VideoFrameHeader.Flags(codec: .hevc).rawValue == 0x10)
        #expect(VideoFrameHeader.Flags.codecMask.rawValue == 0x30)
    }

    /// An M3 agent writes only bits 0 and 1, so everything it sends reads as H.264; and an M4
    /// agent sending H.264 writes the same bytes M3 did (`goldenBytesForAKeyframe`).
    @Test func anM3HeaderDecodesAsH264AndReservedCodecsAreRefused() throws {
        var bytes = try VideoFrameCoding.encode(Frames.make(3, keyframe: true))
        #expect(bytes[1] == 0b11)
        #expect(try VideoFrameCoding.decode(bytes).codec == .h264)
        for reserved: UInt8 in [2, 3] {
            bytes[1] = 0b11 | (reserved << 4)
            #expect(throws: VideoFrameError.unsupportedCodec(reserved)) { try VideoFrameCoding.decode(bytes) }
        }
        // Bits this build has no name for (2, 3, 6, 7) are kept and ignored.
        bytes[1] = 0b1100_1111
        #expect(try VideoFrameCoding.decode(bytes).codec == .h264)
    }

    @Test(arguments: [0, 1, 2, 3])
    func roundTrip(parameterSetCount: Int) throws {
        var frame = Frames.make(77, keyframe: parameterSetCount > 0)
        frame.parameterSets = (0..<parameterSetCount).map { Data(repeating: UInt8($0 + 1), count: $0 * 7 + 1) }
        let decoded = try VideoFrameCoding.decode(try VideoFrameCoding.encode(frame))
        #expect(decoded == frame)
        #expect(decoded.payload.startIndex == 0)
    }

    @Test func prefixPlusPayloadEqualsWholeFrame() throws {
        let frame = Frames.make(5, keyframe: true)
        #expect(try VideoFrameCoding.encodePrefix(of: frame) + frame.payload == (try VideoFrameCoding.encode(frame)))
    }

    @Test func decodesFromASliceWithNonZeroStartIndex() throws {
        let frame = Frames.make(9, keyframe: true)
        let padded = Data([0x02]) + (try VideoFrameCoding.encode(frame))
        #expect(try VideoFrameCoding.decode(padded.dropFirst()) == frame)
    }

    @Test func largerHeaderFromANewerPeerIsSkipped() throws {
        let frame = Frames.make(3, keyframe: true)
        var bytes = try VideoFrameCoding.encode(frame)
        // A future version appends four bytes to the header.
        bytes[0] = 28
        bytes.insert(contentsOf: [0xDE, 0xAD, 0xBE, 0xEF], at: 24)
        #expect(try VideoFrameCoding.decode(bytes) == frame)
    }

    @Test func emptyPayloadAndMaximumFrameID() throws {
        var frame = Frames.make(.max, payload: Data())
        frame.captureTimestamp = MediaTimestamp(microseconds: .max)
        #expect(try VideoFrameCoding.decode(try VideoFrameCoding.encode(frame)) == frame)
    }

    @Test func truncatedInputIsRejected() throws {
        let bytes = try VideoFrameCoding.encode(Frames.make(1, keyframe: true))
        #expect(throws: VideoFrameError.truncated) { try VideoFrameCoding.decode(Data()) }
        #expect(throws: VideoFrameError.truncated) { try VideoFrameCoding.decode(bytes.prefix(23)) }
        for length in 24..<bytes.count {
            #expect(throws: VideoFrameError.lengthMismatch) { try VideoFrameCoding.decode(bytes.prefix(length)) }
        }
        #expect(throws: VideoFrameError.lengthMismatch) { try VideoFrameCoding.decode(bytes + Data([0])) }
    }

    @Test func inconsistentFieldsAreRejected() throws {
        let good = try VideoFrameCoding.encode(Frames.make(1, keyframe: true))

        var smallHeader = good
        smallHeader[0] = 23
        #expect(throws: VideoFrameError.invalidHeaderSize(23)) { try VideoFrameCoding.decode(smallHeader) }

        var hugeHeader = good
        hugeHeader[0] = 255
        #expect(throws: VideoFrameError.self) { try VideoFrameCoding.decode(hugeHeader) }

        var flagWithoutSection = try VideoFrameCoding.encode(Frames.make(1))
        flagWithoutSection[1] |= 0b10
        #expect(throws: VideoFrameError.invalidParameterSets) { try VideoFrameCoding.decode(flagWithoutSection) }

        var badSetLength = good
        badSetLength[26] = 0xFF  // first set claims 0xFF04 bytes
        #expect(throws: VideoFrameError.invalidParameterSets) { try VideoFrameCoding.decode(badSetLength) }

        var badCount = good
        badCount[24] = 9  // nine sets announced, two present
        #expect(throws: VideoFrameError.invalidParameterSets) { try VideoFrameCoding.decode(badCount) }

        var zeroCount = good
        zeroCount[24] = 0
        #expect(throws: VideoFrameError.invalidParameterSets) { try VideoFrameCoding.decode(zeroCount) }
    }

    @Test(arguments: 0..<40 as Range<UInt64>)
    func garbageNeverCrashes(seed: UInt64) {
        var rng = SplitMix64(seed: seed)
        let bytes = Data((0..<Int.random(in: 0...200, using: &rng)).map { _ in UInt8.random(in: 0...255, using: &rng) })
        _ = try? VideoFrameCoding.decode(bytes)
        // Also with a plausible header in front, so the section parser is reached.
        var plausible = (try? VideoFrameCoding.encode(Frames.make(1, keyframe: true))) ?? Data()
        for index in plausible.indices where index >= 16 && Bool.random(using: &rng) {
            plausible[index] = UInt8.random(in: 0...255, using: &rng)
        }
        _ = try? VideoFrameCoding.decode(plausible)
    }

    @Test func oversizedParameterSetsCannotBeEncoded() {
        var frame = Frames.make(1, keyframe: true)
        frame.parameterSets = [Data(repeating: 0, count: 70_000)]
        #expect(throws: VideoFrameError.tooLarge) { try VideoFrameCoding.encode(frame) }
        frame.parameterSets = Array(repeating: Data([1]), count: 256)
        #expect(throws: VideoFrameError.tooLarge) { try VideoFrameCoding.encode(frame) }
    }

    @Test func codecNames() {
        #expect(VideoCodec(rawValue: "h264") == .h264)
        #expect(VideoCodec(rawValue: "av2") == nil)
    }
}
