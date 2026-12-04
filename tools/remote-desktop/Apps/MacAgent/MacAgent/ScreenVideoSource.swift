import CoreMedia
import CoreVideo
import Foundation
import RDMedia
import RDProtocol
import RDSession
import ScreenCaptureKit

/// Captures one display with ScreenCaptureKit and encodes it with `VideoEncoder` (M1-DESIGN §4.1–4.3),
/// H.264 or HEVC as negotiated, at the rate the session's rate controller sets (M4-DESIGN §3, §4).
///
/// Warm capture (M4-DESIGN §8 piece 2, owner decision Q5): `stop()` only pauses. Capture keeps running
/// without encoding for `warmWindow`, so a `start` for the same display, size, codec and cursor mode in that
/// time resumes with a keyframe of the latest picture instead of paying for `SCShareableContent` and
/// `startCapture`. After the window, or on `shutdown()`, everything is torn down.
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
    private let warmWindow: Duration

    /// - Parameter warmWindow: how long a stopped capture stays ready for a matching `start`. Zero: none.
    init(warmWindow: Duration = .seconds(20)) {
        self.warmWindow = warmWindow
    }

    /// What a paused capture can be resumed for.
    private struct WarmKey: Equatable {
        var displayID: CGDirectDisplayID
        var width: Int, height: Int, fps: Int
        var codec: VideoCodec
        var showsCursor: Bool
    }

    // Confined to `queue`.
    private var stream: SCStream?
    private var configuration: SCStreamConfiguration?
    private var encoder: VideoEncoder?
    private var gate: FrameGate?
    private var continuation: AsyncStream<EncodedFrame>.Continuation?
    private var lastPixelBuffer: CVPixelBuffer?
    private var keyframePending = true
    private var epoch: UInt8 = 0
    private var started = false
    private var warmKey: WarmKey?
    private var config: VideoConfig?
    private var paused = false
    private var coolDown: DispatchWorkItem?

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
        let size = Self.size(of: displayID)
        let (width, height) = Self.fit(size, maxWidth: request.maxWidth, maxHeight: request.maxHeight)
        // Above 5 megapixels the encoder can't keep 60 fps (M4-DESIGN §3.1).
        let fps = max(1, min(request.fps, width * height > 5_000_000 ? 30 : 60))
        let showsCursor = request.cursor != "local"   // M4 step 12 draws it on the client
        let key = WarmKey(displayID: displayID, width: width, height: height, fps: fps,
                          codec: VideoCodec(rawValue: request.codec) ?? .h264, showsCursor: showsCursor)
        if let resumed = resume(key, request: request, gate: gate) { return resumed }
        let encoder = try Self.makeEncoder(request: request, width: width, height: height, fps: fps)

        let configuration = SCStreamConfiguration()
        configuration.width = width
        configuration.height = height
        configuration.pixelFormat = kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
        configuration.minimumFrameInterval = CMTime(value: 1, timescale: CMTimeScale(fps))
        configuration.queueDepth = 5
        configuration.showsCursor = showsCursor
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
            self.configuration = configuration
            self.encoder = encoder
            self.gate = gate
            self.continuation = continuation
            self.warmKey = key
            paused = false
            keyframePending = true
            let config = VideoConfig(
                epoch: epoch, codec: encoder.configuration.codec.rawValue, width: width, height: height, fps: fps,
                bitrate: encoder.configuration.bitrate, displayID: displayID,
                displayWidthPoints: size.points.width, displayHeightPoints: size.points.height,
                nativeWidth: size.pixels.width, nativeHeight: size.pixels.height,
                cursor: configuration.showsCursor ? "video" : "local")
            self.config = config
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

    func setRate(bitrate: Int, fps: Int) async {
        let change: (SCStream, SCStreamConfiguration)? = queue.sync {
            guard let encoder, let stream, let configuration = self.configuration else { return nil }
            try? encoder.setBitrate(bitrate)
            let fps = max(1, min(fps, 60))
            guard fps != encoder.configuration.fps else { return nil }
            try? encoder.setFrameRate(fps)
            configuration.minimumFrameInterval = CMTime(value: 1, timescale: CMTimeScale(fps))
            return (stream, configuration)
        }
        // The capture rate follows too, so frames that would only be refused aren't captured at all.
        if let (stream, configuration) = change {
            try? await stream.updateConfiguration(configuration)
        }
    }

    /// Pauses: the session's frames end, capture stays warm for `warmWindow` (see the type's comment).
    func stop() async {
        guard warmWindow > .zero else { return await shutdown() }
        queue.sync {
            guard stream != nil, !paused else { return }
            paused = true
            continuation?.finish()
            continuation = nil
            gate = nil
            let item = DispatchWorkItem { [weak self] in
                guard let self, self.paused else { return }
                let stream = self.stream
                self.teardownLocked()
                Task { try? await stream?.stopCapture() }
            }
            coolDown = item
            queue.asyncAfter(deadline: .now() + warmWindow.timeInterval, execute: item)
        }
    }

    /// Tears capture down now: revoke, Disconnect All, Listening off, and the end of the warm window.
    func shutdown() async {
        let stream: SCStream? = queue.sync {
            let stream = self.stream
            teardownLocked()
            return stream
        }
        try? await stream?.stopCapture()
    }

    /// Resumes a paused capture if it matches `key`: new frames stream and new gate, a new epoch, and
    /// a keyframe of the last captured picture at once. Nil if there is nothing to resume.
    private func resume(_ key: WarmKey, request: StartVideo, gate: FrameGate) -> VideoStream? {
        queue.sync {
            guard paused, warmKey == key, let encoder, var config, let lastPixelBuffer else { return nil }
            coolDown?.cancel()
            coolDown = nil
            paused = false
            let bitrate = request.maxBitrate
                ?? VideoEncoder.Configuration.defaultBitrate(codec: key.codec, width: key.width,
                                                              height: key.height, fps: key.fps)
            try? encoder.setBitrate(bitrate)
            // The last session's rate control may have lowered the frame rate.
            if encoder.configuration.fps != key.fps, let stream, let configuration {
                try? encoder.setFrameRate(key.fps)
                configuration.minimumFrameInterval = CMTime(value: 1, timescale: CMTimeScale(key.fps))
                Task { try? await stream.updateConfiguration(configuration) }
            }
            let (frames, continuation) = AsyncStream<EncodedFrame>.makeStream(bufferingPolicy: .unbounded)
            epoch &+= 1
            config.epoch = epoch
            config.bitrate = bitrate
            self.config = config
            self.gate = gate
            self.continuation = continuation
            keyframePending = true
            encodeLocked(lastPixelBuffer, timestamp: .hostNow)
            return VideoStream(config: config, frames: frames)
        }
    }

    // MARK: On `queue`

    private func teardownLocked() {
        dispatchPrecondition(condition: .onQueue(queue))
        coolDown?.cancel()
        coolDown = nil
        paused = false
        warmKey = nil
        config = nil
        encoder?.finish()
        encoder?.invalidate()
        encoder = nil
        continuation?.finish()
        continuation = nil
        gate = nil
        stream = nil
        configuration = nil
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
                    gate.leave(abandoned: true)
                }
            }
        } catch {
            gate.leave(abandoned: true)
            keyframePending = true
        }
    }

    private static func frameStatus(of sampleBuffer: CMSampleBuffer) -> SCFrameStatus? {
        guard let attachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false)
                as? [[SCStreamFrameInfo: Any]],
              let raw = attachments.first?[.status] as? Int else { return nil }
        return SCFrameStatus(rawValue: raw)
    }

    /// The negotiated codec at the session's start bitrate; H.264 if the HEVC encoder can't be made.
    private static func makeEncoder(request: StartVideo, width: Int, height: Int, fps: Int) throws -> VideoEncoder {
        let codec = VideoCodec(rawValue: request.codec) ?? .h264
        let configuration = VideoEncoder.Configuration(codec: codec, width: width, height: height, fps: fps,
                                                       bitrate: request.maxBitrate)
        // No `catch where` on the typed throw: the Xcode 26.6 compiler crashes on it (CI).
        if codec != .h264, let encoder = try? VideoEncoder(configuration: configuration) {
            return encoder
        }
        var fallback = configuration
        fallback.codec = .h264
        return try VideoEncoder(configuration: fallback)
    }

    struct DisplaySize {
        var points: (width: Int, height: Int)
        var pixels: (width: Int, height: Int)
    }

    /// The display's size in points and its native pixel size.
    static func size(of display: CGDirectDisplayID) -> DisplaySize {
        let mode = CGDisplayCopyDisplayMode(display)
        let points = (mode?.width ?? CGDisplayPixelsWide(display), mode?.height ?? CGDisplayPixelsHigh(display))
        let pixels = (mode?.pixelWidth ?? points.0, mode?.pixelHeight ?? points.1)
        return DisplaySize(points: (points.0, points.1), pixels: (pixels.0, pixels.1))
    }

    /// The native pixel size fitted into the client's box, rounded down to even numbers.
    private static func fit(_ size: DisplaySize, maxWidth: Int, maxHeight: Int) -> (Int, Int) {
        let (nativeWidth, nativeHeight) = size.pixels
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

private extension Duration {
    var timeInterval: TimeInterval {
        let (seconds, attoseconds) = components
        return Double(seconds) + Double(attoseconds) / 1e18
    }
}
