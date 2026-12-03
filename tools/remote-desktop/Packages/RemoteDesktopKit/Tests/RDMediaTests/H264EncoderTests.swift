import CoreMedia
import Foundation
import Testing
@testable import RDMedia

/// Needs a real encoder, so these are skipped where there is none (most CI virtual machines).
@Suite(.enabled(if: H264Encoder.isSupported, "no H.264 encoder with low-latency rate control on this machine"))
struct H264EncoderTests {
    @Test func firstFrameIsAKeyframeWithParameterSetsAndTheRestAreNot() throws {
        let frames = VideoTestSupport.frames(try VideoTestSupport.encode(count: 10))
        #expect(frames.count == 10)
        let first = try #require(frames.first)
        #expect(first.isKeyframe)
        #expect(first.parameterSets.count == 2)
        // NAL unit types: 7 is a sequence parameter set, 8 a picture parameter set.
        #expect(first.parameterSets[0].first.map { $0 & 0x1F } == 7)
        #expect(first.parameterSets[1].first.map { $0 & 0x1F } == 8)
        for frame in frames.dropFirst() {
            #expect(!frame.isKeyframe)
            #expect(frame.parameterSets.isEmpty)
        }
    }

    @Test func payloadIsAVCCAndTimestampsComeBack() throws {
        let frames = VideoTestSupport.frames(try VideoTestSupport.encode(count: 5))
        for (index, frame) in frames.enumerated() {
            #expect(frame.captureTimestamp.microseconds == 1_000_000 + UInt64(index) * 33_333)
            // Walk the length-prefixed NAL units: they must tile the payload exactly.
            var offset = 0
            var nalCount = 0
            while offset + 4 <= frame.payload.count {
                let length = frame.payload[offset..<(offset + 4)].reduce(0) { $0 << 8 | Int($1) }
                offset += 4 + length
                nalCount += 1
            }
            #expect(offset == frame.payload.count)
            #expect(nalCount >= 1)
        }
    }

    @Test func forcedKeyframeMidStream() throws {
        let frames = VideoTestSupport.frames(try VideoTestSupport.encode(count: 12, forceKeyframeAt: [7]))
        #expect(frames.count == 12)
        #expect(frames.enumerated().filter { $0.element.isKeyframe }.map(\.offset) == [0, 7])
        #expect(frames[7].parameterSets.count == 2)
    }

    @Test func encodeWireDecodeRoundTrip() throws {
        let width = 640
        let height = 480
        let encoded = VideoTestSupport.frames(try VideoTestSupport.encode(width: width, height: height, count: 30, forceKeyframeAt: [20]))
        #expect(encoded.count == 30)

        // Through the wire format, as the client would receive them.
        var factory = SampleBufferFactory()
        var sampleBuffers: [CMSampleBuffer] = []
        for frame in encoded {
            let received = try VideoFrameCoding.decode(try VideoFrameCoding.encode(frame))
            #expect(received == frame)
            sampleBuffers.append(try factory.makeSampleBuffer(from: received))
        }
        #expect(factory.dimensions?.width == width)
        #expect(factory.dimensions?.height == height)

        let decoded = try VideoTestSupport.decode(sampleBuffers, format: try #require(factory.formatDescription))
        #expect(decoded.count == 30)
        #expect(decoded.allSatisfy { Int($0.width) == width && Int($0.height) == height })
    }

    @Test func decodingCanRestartFromAForcedKeyframe() throws {
        let encoded = VideoTestSupport.frames(try VideoTestSupport.encode(count: 16, forceKeyframeAt: [10]))
        // A client that missed everything before frame 10 starts cleanly there.
        var factory = SampleBufferFactory()
        let tail = try encoded[10...].map { try factory.makeSampleBuffer(from: $0) }
        let decoded = try VideoTestSupport.decode(tail, format: try #require(factory.formatDescription))
        #expect(decoded.count == 6)
    }

    @Test func encodingAfterInvalidateThrows() throws {
        let encoder = try H264Encoder(configuration: .init(width: 640, height: 480, fps: 30))
        encoder.invalidate()
        #expect(throws: VideoEncoderError.invalidated) {
            try encoder.encode(
                VideoTestSupport.makePixelBuffer(width: 640, height: 480, index: 0),
                timestamp: MediaTimestamp(microseconds: 0)
            ) { _ in }
        }
    }
}

@Suite struct EncoderConfigurationTests {
    @Test func defaultBitrateIsClamped() {
        #expect(H264Encoder.Configuration.defaultBitrate(width: 320, height: 240, fps: 30) == 2_000_000)
        #expect(H264Encoder.Configuration.defaultBitrate(width: 3840, height: 2160, fps: 60) == 20_000_000)
        let mid = H264Encoder.Configuration.defaultBitrate(width: 1920, height: 1200, fps: 60)
        #expect(mid > 2_000_000 && mid < 20_000_000)
        #expect(H264Encoder.Configuration(width: 1920, height: 1200, fps: 60).bitrate == mid)
        #expect(H264Encoder.Configuration(width: 1920, height: 1200, fps: 60, bitrate: 5).bitrate == 5)
    }
}
