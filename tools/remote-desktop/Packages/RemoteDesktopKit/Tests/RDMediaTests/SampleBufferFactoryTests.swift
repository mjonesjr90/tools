import CoreMedia
import Foundation
import Testing
@testable import RDMedia

/// Parameter sets captured from the hardware encoder for 640 × 480, so these tests need no encoder.
enum H264Fixture {
    static let sps = Data([
        0x27, 0x64, 0x00, 0x1E, 0xAC, 0x13, 0x14, 0x70, 0x28, 0x0F, 0x69, 0xA8, 0x08, 0x08, 0x08, 0x3C, 0x20, 0x10, 0x9E,
    ])
    static let pps = Data([0x28, 0xEE, 0x3C, 0xB0])

    /// Not decodable picture data; enough to build sample buffers.
    static func frame(_ frameID: UInt32, keyframe: Bool) -> EncodedFrame {
        EncodedFrame(
            frameID: frameID, captureTimestamp: MediaTimestamp(microseconds: 2_000_000 + UInt64(frameID) * 16_667),
            isKeyframe: keyframe, parameterSets: keyframe ? [sps, pps] : [],
            payload: Data([0, 0, 0, 3, keyframe ? 0x25 : 0x21, 0x88, 0x80]))
    }
}

@Suite struct SampleBufferFactoryTests {
    @Test func parameterSetsGiveAFormatDescriptionWithTheRightSize() throws {
        var factory = SampleBufferFactory()
        #expect(factory.formatDescription == nil)
        #expect(factory.dimensions == nil)
        _ = try factory.makeSampleBuffer(from: H264Fixture.frame(0, keyframe: true))
        let format = try #require(factory.formatDescription)
        #expect(CMFormatDescriptionGetMediaSubType(format) == kCMVideoCodecType_H264)
        #expect(factory.dimensions?.width == 640)
        #expect(factory.dimensions?.height == 480)
        // Round trip: the description hands back the same parameter sets.
        #expect(try EncodedFrame.parameterSets(of: format, codec: .h264) == [H264Fixture.sps, H264Fixture.pps])
    }

    @Test func sampleBufferCarriesPayloadTimestampAndAttachments() throws {
        var factory = SampleBufferFactory()
        let keyframe = H264Fixture.frame(0, keyframe: true)
        let key = try factory.makeSampleBuffer(from: keyframe)
        let delta = try factory.makeSampleBuffer(from: H264Fixture.frame(1, keyframe: false))

        #expect(CMSampleBufferGetTotalSampleSize(key) == keyframe.payload.count)
        #expect(CMSampleBufferGetNumSamples(key) == 1)
        #expect(CMSampleBufferDataIsReady(key))
        let time = CMSampleBufferGetPresentationTimeStamp(key)
        #expect(time.timescale == 1_000_000)
        #expect(time.value == 2_000_000)

        func attachments(_ buffer: CMSampleBuffer) -> [CFString: Any] {
            (CMSampleBufferGetSampleAttachmentsArray(buffer, createIfNecessary: false) as? [[CFString: Any]])?.first ?? [:]
        }
        #expect(attachments(key)[kCMSampleAttachmentKey_DisplayImmediately] as? Bool == true)
        #expect(attachments(key)[kCMSampleAttachmentKey_NotSync] == nil)
        #expect(attachments(delta)[kCMSampleAttachmentKey_DisplayImmediately] as? Bool == true)
        #expect(attachments(delta)[kCMSampleAttachmentKey_NotSync] as? Bool == true)
        #expect(attachments(delta)[kCMSampleAttachmentKey_DependsOnOthers] as? Bool == true)

        let timed = try factory.makeSampleBuffer(from: keyframe, displayImmediately: false)
        #expect(attachments(timed)[kCMSampleAttachmentKey_DisplayImmediately] == nil)
    }

    @Test func encoderOutputConversionReadsBackWhatTheFactoryWrote() throws {
        var factory = SampleBufferFactory()
        let keyframe = H264Fixture.frame(0, keyframe: true)
        let delta = H264Fixture.frame(1, keyframe: false)
        #expect(try EncodedFrame(encoderOutput: try factory.makeSampleBuffer(from: keyframe)) == keyframe)
        // Frame IDs are not carried by sample buffers; the session stamps them when sending.
        var expectedDelta = delta
        expectedDelta.frameID = 0
        #expect(try EncodedFrame(encoderOutput: try factory.makeSampleBuffer(from: delta)) == expectedDelta)
    }

    @Test func formatDescriptionIsReusedUntilParameterSetsChange() throws {
        var factory = SampleBufferFactory()
        _ = try factory.makeSampleBuffer(from: H264Fixture.frame(0, keyframe: true))
        let first = try #require(factory.formatDescription)
        _ = try factory.makeSampleBuffer(from: H264Fixture.frame(1, keyframe: false))
        _ = try factory.makeSampleBuffer(from: H264Fixture.frame(2, keyframe: true))
        #expect(factory.formatDescription === first)
    }

    @Test func nonKeyframeBeforeAnyKeyframeIsRefused() {
        var factory = SampleBufferFactory()
        #expect(throws: SampleBufferError.missingFormatDescription) {
            _ = try factory.makeSampleBuffer(from: H264Fixture.frame(1, keyframe: false))
        }
    }

    @Test func theCodecComesFromTheFrame() throws {
        var factory = SampleBufferFactory()
        #expect(factory.codec == nil)
        _ = try factory.makeSampleBuffer(from: H264Fixture.frame(0, keyframe: true))
        #expect(factory.codec == .h264)
        // A delta frame that says HEVC cannot use the H.264 format.
        var foreign = H264Fixture.frame(1, keyframe: false)
        foreign.codec = .hevc
        #expect(throws: SampleBufferError.missingFormatDescription) { _ = try factory.makeSampleBuffer(from: foreign) }
        // H.264 parameter sets labelled HEVC are refused (two sets, and not HEVC ones), and the
        // factory keeps its format.
        var mislabelled = H264Fixture.frame(2, keyframe: true)
        mislabelled.codec = .hevc
        #expect(throws: SampleBufferError.self) { _ = try factory.makeSampleBuffer(from: mislabelled) }
        #expect(factory.codec == .h264)
        _ = try factory.makeSampleBuffer(from: H264Fixture.frame(3, keyframe: false))
    }

    @Test func badInputIsRefusedWithoutCrashing() {
        var factory = SampleBufferFactory()
        var empty = H264Fixture.frame(0, keyframe: true)
        empty.payload = Data()
        #expect(throws: SampleBufferError.emptyPayload) { _ = try factory.makeSampleBuffer(from: empty) }

        var oneSet = H264Fixture.frame(0, keyframe: true)
        oneSet.parameterSets = [H264Fixture.sps]
        #expect(throws: SampleBufferError.self) { _ = try factory.makeSampleBuffer(from: oneSet) }

        var emptySet = H264Fixture.frame(0, keyframe: true)
        emptySet.parameterSets = [H264Fixture.sps, Data()]
        #expect(throws: SampleBufferError.self) { _ = try factory.makeSampleBuffer(from: emptySet) }

        var garbage = H264Fixture.frame(0, keyframe: true)
        garbage.parameterSets = [Data([0xFF, 0xFF]), Data([0xFF])]
        _ = try? factory.makeSampleBuffer(from: garbage)
    }
}
