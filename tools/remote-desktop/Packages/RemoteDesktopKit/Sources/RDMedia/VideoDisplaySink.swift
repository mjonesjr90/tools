import AVFoundation
import CoreMedia

/// Puts received video frames on screen through an `AVSampleBufferDisplayLayer`, which decodes
/// H.264 and HEVC itself. The codec comes with each frame, so the sink follows whatever the agent sends.
///
/// The sink does not own a view. The app creates the layer (typically the backing layer of a
/// view), keeps it in its view hierarchy, and gives it to the sink:
/// ```swift
/// let sink = VideoDisplaySink(layer: displayLayer)
/// for await frame in session.frames {
///     if sink.enqueue(frame) == .needsKeyframe { await session.requestKeyframe(.decodeError) }
/// }
/// ```
///
/// Frames are shown as soon as they are decoded (no timebase, no pacing): for a remote desktop,
/// the newest picture is always the right one.
///
/// Main-actor only, because the layer's renderer is: create the sink and call it on the main
/// actor. Enqueueing is cheap (decoding happens inside the layer, off the main thread).
@MainActor
public final class VideoDisplaySink {
    public enum EnqueueResult: Sendable, Equatable {
        /// The frame was handed to the layer.
        case displayed
        /// The frame was discarded because the layer can't decode until it gets a keyframe.
        /// Ask the agent for one (`ClientSession.requestKeyframe(.decodeError)`).
        case needsKeyframe
    }

    public let layer: AVSampleBufferDisplayLayer
    /// The picture size of the stream, known once the first keyframe has been enqueued.
    public var dimensions: (width: Int, height: Int)? { factory.dimensions }
    /// True until a keyframe arrives: at the start, after `flush()`, and after a decode failure.
    public private(set) var isAwaitingKeyframe = true
    /// Frames handed to the layer so far.
    public private(set) var displayedCount: UInt64 = 0

    private var factory: SampleBufferFactory

    /// The codec of the stream, known once the first keyframe has been enqueued.
    public var codec: VideoCodec? { factory.codec }

    public init(layer: AVSampleBufferDisplayLayer) {
        self.layer = layer
        factory = SampleBufferFactory()
    }

    /// Hands one frame to the layer. Frames must come in decode order, as `ClientSession.frames`
    /// delivers them.
    @discardableResult
    public func enqueue(_ frame: EncodedFrame) -> EnqueueResult {
        // The system can invalidate the layer's decoder at any time, most often when the app
        // goes to the background. Nothing decodes again until a flush and a keyframe.
        if rendererNeedsFlush {
            flush()
        }
        if isAwaitingKeyframe, !frame.isKeyframe {
            return .needsKeyframe
        }
        let sampleBuffer: CMSampleBuffer
        do {
            sampleBuffer = try factory.makeSampleBuffer(from: frame, displayImmediately: true)
        } catch {
            // A frame that can't be wrapped breaks the chain for the frames after it.
            flush()
            return .needsKeyframe
        }
        Self.enqueue(sampleBuffer, on: layer)
        isAwaitingKeyframe = false
        displayedCount += 1
        return .displayed
    }

    /// Discards everything queued in the layer and waits for a keyframe. Call when the app
    /// returns to the foreground, then request a keyframe with reason `.foreground`.
    /// - Parameter removingImage: Also clear the picture currently shown.
    public func flush(removingImage: Bool = false) {
        isAwaitingKeyframe = true
        Self.flush(layer, removingImage: removingImage)
    }

    private var rendererNeedsFlush: Bool { Self.needsFlush(layer) }

    // MARK: Layer calls
    //
    // The only uses of the classic enqueue API, which the iOS 27 / macOS 26 SDK deprecates in
    // favour of the new video renderer. Agreed for M1 (docs/M1-DESIGN.md §10); the M4 migration
    // changes these three functions only.

    private static func needsFlush(_ layer: AVSampleBufferDisplayLayer) -> Bool {
        let renderer = layer.sampleBufferRenderer
        return renderer.status == .failed || renderer.requiresFlushToResumeDecoding
    }

    private static func enqueue(_ sampleBuffer: CMSampleBuffer, on layer: AVSampleBufferDisplayLayer) {
        layer.sampleBufferRenderer.enqueue(sampleBuffer)
    }

    private static func flush(_ layer: AVSampleBufferDisplayLayer, removingImage: Bool) {
        layer.sampleBufferRenderer.flush(removingDisplayedImage: removingImage, completionHandler: nil)
    }
}
