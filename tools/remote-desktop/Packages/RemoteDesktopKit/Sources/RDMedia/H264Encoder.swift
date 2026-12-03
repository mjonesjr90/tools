import CoreMedia
import CoreVideo
import Foundation
import VideoToolbox

public enum VideoEncoderError: Error, Equatable {
    /// No encoder with low-latency rate control is available (for example on a virtual machine).
    case sessionCreationFailed(status: Int32)
    case propertyFailed(key: String, status: Int32)
    case encodeFailed(status: Int32)
    case invalidated
}

/// A low-latency H.264 encoder on VideoToolbox: real time, no frame reordering, one IDR at the
/// start and then only on request.
///
/// Not `Sendable`: create and use it from one isolation domain (in the Mac app, the capture
/// actor). Output arrives on a VideoToolbox thread, in encode order.
public final class H264Encoder {
    public struct Configuration: Sendable, Equatable {
        public var width: Int
        public var height: Int
        public var fps: Int
        /// Target average bitrate, bits per second.
        public var bitrate: Int

        public init(width: Int, height: Int, fps: Int, bitrate: Int? = nil) {
            self.width = width
            self.height = height
            self.fps = fps
            self.bitrate = bitrate ?? Self.defaultBitrate(width: width, height: height, fps: fps)
        }

        /// About 0.07 bits per pixel per frame, kept between 2 and 20 Mbit/s.
        public static func defaultBitrate(width: Int, height: Int, fps: Int) -> Int {
            min(max(Int(Double(width * height * fps) * 0.07), 2_000_000), 20_000_000)
        }
    }

    public enum Output: Sendable {
        /// An encoded frame. `streamID`, `epoch` and `frameID` are unset; the session stamps them.
        case frame(EncodedFrame)
        /// The encoder chose not to emit this frame. Nothing references it, so the stream stays decodable.
        case dropped
        case failed(VideoEncoderError)
    }

    public let configuration: Configuration
    private var session: VTCompressionSession?

    /// Whether this machine can create the encoder at all. Hardware H.264 with low-latency rate
    /// control exists on every Apple silicon Mac, but not in most virtual machines.
    public static let isSupported: Bool = {
        (try? H264Encoder(configuration: .init(width: 640, height: 480, fps: 30))) != nil
    }()

    public init(configuration: Configuration) throws(VideoEncoderError) {
        self.configuration = configuration
        let specification: [CFString: Any] = [
            kVTVideoEncoderSpecification_EnableLowLatencyRateControl: true
        ]
        var session: VTCompressionSession?
        let status = VTCompressionSessionCreate(
            allocator: kCFAllocatorDefault, width: Int32(configuration.width), height: Int32(configuration.height),
            codecType: kCMVideoCodecType_H264, encoderSpecification: specification as CFDictionary,
            imageBufferAttributes: nil, compressedDataAllocator: nil, outputCallback: nil, refcon: nil,
            compressionSessionOut: &session)
        guard status == noErr, let session else { throw .sessionCreationFailed(status: status) }
        self.session = session

        func set(_ key: CFString, _ value: CFTypeRef, required: Bool = true) throws(VideoEncoderError) {
            let status = VTSessionSetProperty(session, key: key, value: value)
            if status != noErr && required {
                VTCompressionSessionInvalidate(session)
                throw .propertyFailed(key: key as String, status: status)
            }
        }
        try set(kVTCompressionPropertyKey_RealTime, kCFBooleanTrue)
        try set(kVTCompressionPropertyKey_AllowFrameReordering, kCFBooleanFalse)
        try set(kVTCompressionPropertyKey_ProfileLevel, kVTProfileLevel_H264_High_AutoLevel)
        try set(kVTCompressionPropertyKey_AverageBitRate, configuration.bitrate as CFNumber)
        try set(kVTCompressionPropertyKey_ExpectedFrameRate, configuration.fps as CFNumber)
        // No periodic keyframes: one at the start, then only when the client asks.
        try set(kVTCompressionPropertyKey_MaxKeyFrameInterval, Int32.max as CFNumber, required: false)
        try set(kVTCompressionPropertyKey_PrioritizeEncodingSpeedOverQuality, kCFBooleanTrue, required: false)
        try set(kVTCompressionPropertyKey_MaxFrameDelayCount, 0 as CFNumber, required: false)
        try set(kVTCompressionPropertyKey_ColorPrimaries, kCVImageBufferColorPrimaries_ITU_R_709_2, required: false)
        try set(kVTCompressionPropertyKey_TransferFunction, kCVImageBufferTransferFunction_ITU_R_709_2, required: false)
        try set(kVTCompressionPropertyKey_YCbCrMatrix, kCVImageBufferYCbCrMatrix_ITU_R_709_2, required: false)
        VTCompressionSessionPrepareToEncodeFrames(session)
    }

    /// Submits one frame. `onOutput` is called exactly once for it, on a VideoToolbox thread,
    /// unless this method throws (then it is not called).
    ///
    /// - Parameters:
    ///   - pixelBuffer: The captured frame; `420v` avoids a colour conversion.
    ///   - timestamp: The capture time. It comes back as `EncodedFrame.captureTimestamp`.
    ///   - forceKeyframe: Encode this frame as an IDR. The first frame is always one.
    public func encode(
        _ pixelBuffer: CVPixelBuffer, timestamp: MediaTimestamp, forceKeyframe: Bool = false,
        onOutput: @escaping @Sendable (Output) -> Void
    ) throws(VideoEncoderError) {
        guard let session else { throw .invalidated }
        let properties: CFDictionary? =
            forceKeyframe ? [kVTEncodeFrameOptionKey_ForceKeyFrame: true] as CFDictionary : nil
        let status = VTCompressionSessionEncodeFrame(
            session, imageBuffer: pixelBuffer,
            presentationTimeStamp: CMTime(value: CMTimeValue(clamping: timestamp.microseconds), timescale: 1_000_000),
            duration: .invalid, frameProperties: properties, infoFlagsOut: nil
        ) { status, flags, sampleBuffer in
            guard status == noErr else {
                onOutput(.failed(.encodeFailed(status: status)))
                return
            }
            guard let sampleBuffer, !flags.contains(.frameDropped) else {
                onOutput(.dropped)
                return
            }
            do {
                onOutput(.frame(try EncodedFrame(encoderOutput: sampleBuffer, codec: .h264)))
            } catch {
                onOutput(.failed(.encodeFailed(status: -1)))
            }
        }
        guard status == noErr else { throw .encodeFailed(status: status) }
    }

    /// Waits for every submitted frame to be output.
    public func finish() {
        guard let session else { return }
        VTCompressionSessionCompleteFrames(session, untilPresentationTimeStamp: .invalid)
    }

    /// Releases the encoder. Further `encode` calls throw `invalidated`.
    public func invalidate() {
        guard let session else { return }
        VTCompressionSessionInvalidate(session)
        self.session = nil
    }

    deinit {
        if let session { VTCompressionSessionInvalidate(session) }
    }
}
