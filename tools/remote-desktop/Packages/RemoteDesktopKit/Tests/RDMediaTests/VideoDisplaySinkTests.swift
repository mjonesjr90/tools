import AVFoundation
import Foundation
import Testing
@testable import RDMedia

/// The sink's bookkeeping against a real (off-screen) display layer. Whether pixels appear is
/// checked by eye in the loopback viewer; these tests cover the keyframe rules.
@MainActor
@Suite struct VideoDisplaySinkTests {
    @Test func waitsForAKeyframeBeforeDisplayingAnything() {
        let sink = VideoDisplaySink(layer: AVSampleBufferDisplayLayer())
        #expect(sink.isAwaitingKeyframe)
        #expect(sink.dimensions == nil)
        #expect(sink.enqueue(H264Fixture.frame(1, keyframe: false)) == .needsKeyframe)
        #expect(sink.displayedCount == 0)

        #expect(sink.enqueue(H264Fixture.frame(2, keyframe: true)) == .displayed)
        #expect(!sink.isAwaitingKeyframe)
        #expect(sink.dimensions?.width == 640)
        #expect(sink.dimensions?.height == 480)
        #expect(sink.enqueue(H264Fixture.frame(3, keyframe: false)) == .displayed)
        #expect(sink.displayedCount == 2)
    }

    @Test func flushGoesBackToWaitingForAKeyframe() {
        let sink = VideoDisplaySink(layer: AVSampleBufferDisplayLayer())
        #expect(sink.enqueue(H264Fixture.frame(0, keyframe: true)) == .displayed)
        sink.flush()
        #expect(sink.isAwaitingKeyframe)
        #expect(sink.enqueue(H264Fixture.frame(1, keyframe: false)) == .needsKeyframe)
        #expect(sink.enqueue(H264Fixture.frame(2, keyframe: true)) == .displayed)
        sink.flush(removingImage: true)
        #expect(sink.isAwaitingKeyframe)
    }

    @Test func aFrameThatCannotBeWrappedAsksForAKeyframe() {
        let sink = VideoDisplaySink(layer: AVSampleBufferDisplayLayer())
        #expect(sink.enqueue(H264Fixture.frame(0, keyframe: true)) == .displayed)
        var broken = H264Fixture.frame(1, keyframe: false)
        broken.payload = Data()
        #expect(sink.enqueue(broken) == .needsKeyframe)
        #expect(sink.isAwaitingKeyframe)
        #expect(sink.enqueue(H264Fixture.frame(2, keyframe: false)) == .needsKeyframe)
        #expect(sink.enqueue(H264Fixture.frame(3, keyframe: true)) == .displayed)
    }

    @Test(.enabled(if: H264Encoder.isSupported, "needs a hardware H.264 encoder"))
    func acceptsRealEncoderOutput() throws {
        let frames = VideoTestSupport.frames(try VideoTestSupport.encode(count: 12, forceKeyframeAt: [6]))
        try #require(frames.count == 12)
        let layer = AVSampleBufferDisplayLayer()
        let sink = VideoDisplaySink(layer: layer)
        for frame in frames {
            #expect(sink.enqueue(frame) == .displayed)
        }
        #expect(sink.displayedCount == 12)
        #expect(sink.dimensions?.width == 640)
        #expect(layer.sampleBufferRenderer.status != .failed)
    }
}
