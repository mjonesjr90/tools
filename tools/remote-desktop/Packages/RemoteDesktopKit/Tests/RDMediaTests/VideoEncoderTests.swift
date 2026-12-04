import CoreMedia
import Foundation
import Synchronization
import Testing
@testable import RDMedia

/// Needs a real encoder, so each test returns early where there is none (most CI virtual machines).
@Suite struct VideoEncoderTests {
    /// The NAL unit types of the parameter sets, in order.
    static func parameterSetTypes(_ frame: EncodedFrame) -> [UInt8] {
        frame.parameterSets.compactMap { set in
            set.first.map { frame.codec == .h264 ? $0 & 0x1F : ($0 >> 1) & 0x3F }
        }
    }

    @Test(arguments: VideoCodec.allCases)
    func firstFrameIsAKeyframeWithParameterSetsAndTheRestAreNot(codec: VideoCodec) throws {
        guard VideoEncoder.isSupported(codec) else { return }
        let frames = VideoTestSupport.frames(try VideoTestSupport.encode(codec: codec, count: 10))
        #expect(frames.count == 10)
        let first = try #require(frames.first)
        #expect(first.isKeyframe)
        // H.264: sequence and picture parameter sets (7, 8). HEVC: video, sequence, picture (32, 33, 34).
        #expect(Self.parameterSetTypes(first) == (codec == .h264 ? [7, 8] : [32, 33, 34]))
        for frame in frames {
            #expect(frame.codec == codec)
        }
        for frame in frames.dropFirst() {
            #expect(!frame.isKeyframe)
            #expect(frame.parameterSets.isEmpty)
        }
    }

    @Test(arguments: VideoCodec.allCases)
    func payloadIsLengthPrefixedAndTimestampsComeBack(codec: VideoCodec) throws {
        guard VideoEncoder.isSupported(codec) else { return }
        let frames = VideoTestSupport.frames(try VideoTestSupport.encode(codec: codec, count: 5))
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

    @Test(arguments: VideoCodec.allCases)
    func forcedKeyframeMidStream(codec: VideoCodec) throws {
        guard VideoEncoder.isSupported(codec) else { return }
        let frames = VideoTestSupport.frames(try VideoTestSupport.encode(codec: codec, count: 12, forceKeyframeAt: [7]))
        #expect(frames.count == 12)
        #expect(frames.enumerated().filter { $0.element.isKeyframe }.map(\.offset) == [0, 7])
        #expect(frames[7].parameterSets.count == (codec == .h264 ? 2 : 3))
    }

    @Test(arguments: VideoCodec.allCases)
    func encodeWireDecodeRoundTrip(codec: VideoCodec) throws {
        guard VideoEncoder.isSupported(codec) else { return }
        let width = 640
        let height = 480
        let encoded = VideoTestSupport.frames(
            try VideoTestSupport.encode(codec: codec, width: width, height: height, count: 30, forceKeyframeAt: [20]))
        #expect(encoded.count == 30)

        // Through the wire format, as the client would receive them.
        var factory = SampleBufferFactory()
        var sampleBuffers: [CMSampleBuffer] = []
        for frame in encoded {
            let received = try VideoFrameCoding.decode(try VideoFrameCoding.encode(frame))
            #expect(received == frame)
            sampleBuffers.append(try factory.makeSampleBuffer(from: received))
        }
        #expect(factory.codec == codec)
        #expect(factory.dimensions?.width == width)
        #expect(factory.dimensions?.height == height)
        let format = try #require(factory.formatDescription)
        #expect(CMFormatDescriptionGetMediaSubType(format) == (codec == .h264 ? kCMVideoCodecType_H264 : kCMVideoCodecType_HEVC))
        #expect(try EncodedFrame.parameterSets(of: format, codec: codec) == encoded[20].parameterSets)

        let decoded = try VideoTestSupport.decode(sampleBuffers, format: format)
        #expect(decoded.count == 30)
        #expect(decoded.allSatisfy { Int($0.width) == width && Int($0.height) == height })
    }

    @Test(arguments: VideoCodec.allCases)
    func decodingCanRestartFromAForcedKeyframe(codec: VideoCodec) throws {
        guard VideoEncoder.isSupported(codec) else { return }
        let encoded = VideoTestSupport.frames(try VideoTestSupport.encode(codec: codec, count: 16, forceKeyframeAt: [10]))
        // A client that missed everything before frame 10 starts cleanly there.
        var factory = SampleBufferFactory()
        let tail = try encoded[10...].map { try factory.makeSampleBuffer(from: $0) }
        let decoded = try VideoTestSupport.decode(tail, format: try #require(factory.formatDescription))
        #expect(decoded.count == 6)
    }

    /// One factory, a stream that changes codec: the format is rebuilt at the new codec's keyframe,
    /// and every frame of both halves decodes.
    @Test func aCodecSwitchMidStreamRebuildsTheFormat() throws {
        guard VideoEncoder.isSupported(.h264), VideoEncoder.isSupported(.hevc) else { return }
        let h264 = VideoTestSupport.frames(try VideoTestSupport.encode(codec: .h264, count: 8))
        let hevc = VideoTestSupport.frames(try VideoTestSupport.encode(codec: .hevc, count: 8, firstTimestamp: 2_000_000))
        var factory = SampleBufferFactory()
        let first = try h264.map { try factory.makeSampleBuffer(from: $0) }
        let h264Format = try #require(factory.formatDescription)
        #expect(try VideoTestSupport.decode(first, format: h264Format).count == 8)

        // A delta frame of the other codec has no format to go with.
        #expect(throws: SampleBufferError.missingFormatDescription) { _ = try factory.makeSampleBuffer(from: hevc[1]) }
        #expect(factory.codec == .h264)

        let second = try hevc.map { try factory.makeSampleBuffer(from: $0) }
        let hevcFormat = try #require(factory.formatDescription)
        #expect(factory.codec == .hevc)
        #expect(hevcFormat !== h264Format)
        #expect(CMFormatDescriptionGetMediaSubType(hevcFormat) == kCMVideoCodecType_HEVC)
        #expect(try VideoTestSupport.decode(second, format: hevcFormat).count == 8)
    }

    /// Noise does not compress, so the output is as large as rate control allows: lowering the
    /// target must lower what comes out, without a keyframe and within a second of frames.
    @Test(arguments: VideoCodec.allCases)
    func setBitrateLowersTheOutputRateWithinASecond(codec: VideoCodec) throws {
        guard VideoEncoder.isSupported(codec) else { return }
        let width = 640
        let height = 480
        let fps = 30
        let encoder = try VideoEncoder(configuration: .init(codec: codec, width: width, height: height, fps: fps, bitrate: 4_000_000))
        #expect(encoder.configuration.bitrate == 4_000_000)
        let sizes = Mutex<[Int: Int]>([:])
        let keyframes = Mutex<[Int]>([])
        var rng = SplitMix64(seed: 7)
        // A few noise pictures in rotation: no two neighbours are alike, which is all the encoder sees.
        let pictures = (0..<8).map { _ in VideoTestSupport.makeNoiseBuffer(width: width, height: height, rng: &rng) }
        // Seconds 0–1 at 4 Mbit/s, then seconds 2–4 at 500 kbit/s.
        for index in 0..<(fps * 5) {
            if index == fps * 2 {
                try encoder.setBitrate(500_000)
                #expect(encoder.configuration.bitrate == 500_000)
            }
            try encoder.encode(
                pictures[index % pictures.count],
                timestamp: MediaTimestamp(microseconds: 1_000_000 + UInt64(index) * 1_000_000 / UInt64(fps))
            ) { output in
                guard case .frame(let frame) = output else { return }
                sizes.withLock { $0[index] = frame.payload.count }
                if frame.isKeyframe { keyframes.withLock { $0.append(index) } }
            }
        }
        encoder.finish()
        encoder.invalidate()
        func bitsInSecond(_ second: Int) -> Int {
            sizes.withLock { sizes in (second * fps..<(second + 1) * fps).reduce(0) { $0 + (sizes[$1] ?? 0) } * 8 }
        }
        let before = bitsInSecond(1)
        #expect(before > 2_000_000, "the encoder should come near its 4 Mbit/s target on noise, got \(before)")
        // The second right after the change already holds the transition, and is well down.
        #expect(bitsInSecond(2) < before / 2, "in the second after setBitrate(500k) the output was still \(bitsInSecond(2)) bit/s")
        #expect(bitsInSecond(3) < 1_000_000)
        #expect(bitsInSecond(4) < 1_000_000)
        #expect(keyframes.withLock { $0 } == [0])
    }

    @Test(arguments: VideoCodec.allCases)
    func setFrameRateIsAcceptedOnARunningEncoder(codec: VideoCodec) throws {
        guard VideoEncoder.isSupported(codec) else { return }
        let encoder = try VideoEncoder(configuration: .init(codec: codec, width: 640, height: 480, fps: 60))
        let frames = Mutex<[EncodedFrame]>([])
        for index in 0..<12 {
            if index == 6 {
                try encoder.setFrameRate(30)
                #expect(encoder.configuration.fps == 30)
            }
            try encoder.encode(
                VideoTestSupport.makePixelBuffer(width: 640, height: 480, index: index),
                timestamp: MediaTimestamp(microseconds: 1_000_000 + UInt64(index) * 16_667)
            ) { output in
                if case .frame(let frame) = output { frames.withLock { $0.append(frame) } }
            }
        }
        encoder.finish()
        encoder.invalidate()
        // No keyframe at the change.
        #expect(frames.withLock { $0.filter(\.isKeyframe).count } == 1)
    }

    @Test func anInvalidatedEncoderThrows() throws {
        guard VideoEncoder.isSupported(.h264) else { return }
        let encoder = try VideoEncoder(configuration: .init(width: 640, height: 480, fps: 30))
        encoder.invalidate()
        #expect(throws: VideoEncoderError.invalidated) {
            try encoder.encode(
                VideoTestSupport.makePixelBuffer(width: 640, height: 480, index: 0),
                timestamp: MediaTimestamp(microseconds: 0)
            ) { _ in }
        }
        #expect(throws: VideoEncoderError.invalidated) { try encoder.setBitrate(1_000_000) }
        #expect(throws: VideoEncoderError.invalidated) { try encoder.setFrameRate(30) }
    }
}

@Suite struct EncoderConfigurationTests {
    typealias Configuration = VideoEncoder.Configuration

    @Test func defaultBitrateIsClamped() {
        #expect(Configuration.defaultBitrate(codec: .h264, width: 320, height: 240, fps: 30) == 2_000_000)
        #expect(Configuration.defaultBitrate(codec: .h264, width: 3840, height: 2160, fps: 60) == 20_000_000)
        let mid = Configuration.defaultBitrate(codec: .h264, width: 1920, height: 1200, fps: 60)
        #expect(mid > 2_000_000 && mid < 20_000_000)
        #expect(Configuration(width: 1920, height: 1200, fps: 60).bitrate == mid)
        #expect(Configuration(width: 1920, height: 1200, fps: 60).codec == .h264)
        #expect(Configuration(width: 1920, height: 1200, fps: 60, bitrate: 5).bitrate == 5)
    }

    @Test func hevcNeedsFewerBitsForTheSameSize() {
        let h264 = Configuration.defaultBitrate(codec: .h264, width: 2034, height: 1326, fps: 60)
        let hevc = Configuration.defaultBitrate(codec: .hevc, width: 2034, height: 1326, fps: 60)
        #expect(h264 == Int(Double(2034 * 1326 * 60) * 0.07))
        #expect(hevc == Int(Double(2034 * 1326 * 60) * 0.05))
        #expect(Configuration(codec: .hevc, width: 2034, height: 1326, fps: 60).bitrate == hevc)
    }
}
