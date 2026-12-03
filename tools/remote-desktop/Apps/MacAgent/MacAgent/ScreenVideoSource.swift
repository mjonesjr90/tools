import CoreMedia
import CoreVideo
import Foundation
import RDMedia
import RDProtocol
import RDSession
import ScreenCaptureKit

/// Captures one display with ScreenCaptureKit and encodes it with `H264Encoder` (M1-DESIGN §4.1–4.3).
///
/// All mutable state, including the non-Sendable encoder, lives on `queue`, which is also the
/// ScreenCaptureKit sample-handler queue, so frames are encoded in capture order without hops.
final class ScreenVideoSource: NSObject, VideoSource, @unchecked Sendable {
    enum Failure: VideoFailureConvertible, CustomStringConvertible {
        case permissionDenied
        case displayNotFound(UInt32)

        var description: String {
            switch self {
            case .permissionDenied: "Screen Recording permission is not granted"
            case .displayNotFound(let id): "Display \(id) not found"
            }
        }

        /// Sent to the client as `videoFailed` (M2-DESIGN §7.1).
        var videoFailure: VideoFailed {
            switch self {
            case .permissionDenied: VideoFailed(code: .permissionDenied, message: description)
            case .displayNotFound: VideoFailed(code: .displayNotFound, message: description)
            }
        }
    }

    private let queue = DispatchQueue(label: "rd.capture", qos: .userInteractive)

    // Confined to `queue`.
    private var stream: SCStream?
    private var encoder: H264Encoder?
    private var gate: FrameGate?
    private var continuation: AsyncStream<EncodedFrame>.Continuation?
    private var lastPixelBuffer: CVPixelBuffer?
    private var keyframePending = true
    private var epoch: UInt8 = 0
    private var started = false

    func start(_ request: StartVideo, gate: FrameGate) async throws -> VideoStream {
        guard CGPreflightScreenCaptureAccess() else { throw Failure.permissionDenied }
        // A sleeping display isn't listed; wake it first (lid closed + idle external display, display sleep).
        await DisplayWake.wakeAndWait()
        let displayID = request.displayID ?? CGMainDisplayID()
        var content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        if !content.displays.contains(where: { $0.displayID == displayID }) {
            // Just woken: the list can lag the display coming on by a moment.
            try? await Task.sleep(for: .seconds(1))
            content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        }
        guard let display = content.displays.first(where: { $0.displayID == displayID }) else {
            throw Failure.displayNotFound(displayID)
        }
        let (width, height) = Self.fit(display: displayID, maxWidth: request.maxWidth, maxHeight: request.maxHeight)
        let fps = max(1, min(request.fps, 60))
        let encoder = try H264Encoder(configuration: .init(width: width, height: height, fps: fps))

        let configuration = SCStreamConfiguration()
        configuration.width = width
        configuration.height = height
        configuration.pixelFormat = kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
        configuration.minimumFrameInterval = CMTime(value: 1, timescale: CMTimeScale(fps))
        configuration.queueDepth = 5
        configuration.showsCursor = true          // M4 sends the cursor separately
        configuration.capturesAudio = false       // M8
        configuration.colorSpaceName = CGColorSpace.sRGB

        let (frames, continuation) = AsyncStream<EncodedFrame>.makeStream(bufferingPolicy: .unbounded)
        let newStream = SCStream(filter: SCContentFilter(display: display, excludingWindows: []),
                                 configuration: configuration, delegate: nil)
        try newStream.addStreamOutput(self, type: .screen, sampleHandlerQueue: queue)

        // Swap in the new pipeline; a restart finishes the previous stream and bumps the epoch.
        let (oldStream, config): (SCStream?, VideoConfig) = queue.sync {
            let old = stream
            teardownLocked()
            if started { epoch &+= 1 }
            started = true
            self.stream = newStream
            self.encoder = encoder
            self.gate = gate
            self.continuation = continuation
            keyframePending = true
            let config = VideoConfig(epoch: epoch, width: width, height: height, fps: fps,
                                     bitrate: encoder.configuration.bitrate, displayID: displayID)
            return (old, config)
        }
        try? await oldStream?.stopCapture()
        try await newStream.startCapture()
        return VideoStream(config: config, frames: frames)
    }

    func requestKeyframe(_ request: RequestKeyframe) async {
        queue.async { [self] in
            keyframePending = true
            // A static screen produces no new frames, so re-encode the last one now.
            if let lastPixelBuffer {
                encodeLocked(lastPixelBuffer, timestamp: .hostNow)
            }
        }
    }

    func stop() async {
        let stream: SCStream? = queue.sync {
            let stream = self.stream
            teardownLocked()
            return stream
        }
        try? await stream?.stopCapture()
    }

    // MARK: On `queue`

    private func teardownLocked() {
        dispatchPrecondition(condition: .onQueue(queue))
        encoder?.finish()
        encoder?.invalidate()
        encoder = nil
        continuation?.finish()
        continuation = nil
        gate = nil
        stream = nil
        lastPixelBuffer = nil
    }

    fileprivate func handle(_ sampleBuffer: CMSampleBuffer) {
        dispatchPrecondition(condition: .onQueue(queue))
        // Idle frames (nothing changed) carry no new image: skip them to save bandwidth.
        guard sampleBuffer.isValid, Self.frameStatus(of: sampleBuffer) == .complete,
              let pixelBuffer = sampleBuffer.imageBuffer else { return }
        lastPixelBuffer = pixelBuffer
        let timestamp = MediaTimestamp(seconds: sampleBuffer.presentationTimeStamp.seconds)
        encodeLocked(pixelBuffer, timestamp: timestamp)
    }

    private func encodeLocked(_ pixelBuffer: CVPixelBuffer, timestamp: MediaTimestamp) {
        dispatchPrecondition(condition: .onQueue(queue))
        guard let encoder, let gate, let continuation else { return }
        // Backpressure: never queue more than `gate.limit` frames ahead of the network.
        guard gate.tryEnter() else { return }
        let force = keyframePending
        keyframePending = false
        do {
            try encoder.encode(pixelBuffer, timestamp: timestamp, forceKeyframe: force) { output in
                switch output {
                case .frame(let frame):
                    if case .terminated = continuation.yield(frame) { gate.leave() }
                case .dropped, .failed:
                    gate.leave()
                }
            }
        } catch {
            gate.leave()
            keyframePending = true
        }
    }

    private static func frameStatus(of sampleBuffer: CMSampleBuffer) -> SCFrameStatus? {
        guard let attachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false)
                as? [[SCStreamFrameInfo: Any]],
              let raw = attachments.first?[.status] as? Int else { return nil }
        return SCFrameStatus(rawValue: raw)
    }

    /// The display's native pixel size, fitted into the client's box, rounded down to even numbers.
    private static func fit(display: CGDirectDisplayID, maxWidth: Int, maxHeight: Int) -> (Int, Int) {
        let mode = CGDisplayCopyDisplayMode(display)
        let nativeWidth = mode?.pixelWidth ?? CGDisplayPixelsWide(display)
        let nativeHeight = mode?.pixelHeight ?? CGDisplayPixelsHigh(display)
        let scale = min(1, Double(maxWidth) / Double(nativeWidth), Double(maxHeight) / Double(nativeHeight))
        let even = { (value: Double) in max(2, Int(value) & ~1) }
        return (even(Double(nativeWidth) * scale), even(Double(nativeHeight) * scale))
    }
}

extension ScreenVideoSource: SCStreamOutput {
    func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .screen else { return }
        handle(sampleBuffer)
    }
}
