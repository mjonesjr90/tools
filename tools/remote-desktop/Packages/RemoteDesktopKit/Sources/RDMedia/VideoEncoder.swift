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

/// A low-latency H.264 or HEVC encoder on VideoToolbox: real time, no frame reordering, one IDR
/// at the start and then only on request. The bitrate and the expected frame rate can be changed
/// while it runs, without a restart and without a keyframe (docs/M4-DESIGN.md §3.1).
///
/// Not `Sendable`: create and use it from one isolation domain (in the Mac app, the capture
/// actor). Output arrives on a VideoToolbox thread, in encode order.
public final class VideoEncoder {
    public struct Configuration: Sendable, Equatable {
        public var codec: VideoCodec
        public var width: Int
        public var height: Int
        public var fps: Int
        /// Target average bitrate, bits per second.
        public var bitrate: Int

        /// - Parameter bitrate: `nil` uses `defaultBitrate`, the quality ceiling for this size.
        public init(codec: VideoCodec = .h264, width: Int, height: Int, fps: Int, bitrate: Int? = nil) {
            self.codec = codec
            self.width = width
            self.height = height
            self.fps = fps
            self.bitrate = bitrate ?? Self.defaultBitrate(codec: codec, width: width, height: height, fps: fps)
        }

        /// The quality ceiling: more bits than this buy nothing visible on screen content. About
        /// 0.07 bits per pixel per frame for H.264 and 0.05 for HEVC, kept between 2 and 20 Mbit/s.
        public static func defaultBitrate(codec: VideoCodec, width: Int, height: Int, fps: Int) -> Int {
            let bitsPerPixel = codec == .hevc ? 0.05 : 0.07
            return min(max(Int(Double(width * height * fps) * bitsPerPixel), 2_000_000), 20_000_000)
        }
    }

    public enum Output: Sendable {
        /// An encoded frame. `streamID`, `epoch` and `frameID` are unset; the session stamps them.
        case frame(EncodedFrame)
        /// The encoder chose not to emit this frame. Nothing references it, so the stream stays decodable.
        case dropped
        case failed(VideoEncoderError)
    }

    /// What the encoder is set to now: `bitrate` and `fps` follow `setBitrate` and `setFrameRate`.
    public private(set) var configuration: Configuration
    private var session: VTCompressionSession?

    /// Whether this machine can create the low-latency encoder for `codec` at all. True for both
    /// codecs on Apple silicon Macs; false in most virtual machines. Tried once per codec.
    public static func isSupported(_ codec: VideoCodec) -> Bool {
        switch codec {
        case .h264: h264Supported
        case .hevc: hevcSupported
        }
    }

    private static let h264Supported = canCreate(.h264)
    private static let hevcSupported = canCreate(.hevc)

    private static func canCreate(_ codec: VideoCodec) -> Bool {
        (try? VideoEncoder(configuration: .init(codec: codec, width: 640, height: 480, fps: 30))) != nil
    }

    public init(configuration: Configuration) throws(VideoEncoderError) {
        self.configuration = configuration
        let specification: [CFString: Any] = [
            kVTVideoEncoderSpecification_EnableLowLatencyRateControl: true
        ]
        let codecType: CMVideoCodecType
        let profile: CFString
        switch configuration.codec {
        case .h264: (codecType, profile) = (kCMVideoCodecType_H264, kVTProfileLevel_H264_High_AutoLevel)
        // Main, 8-bit 4:2:0. VideoToolbox has no 4:4:4 HEVC profile to ask for.
        case .hevc: (codecType, profile) = (kCMVideoCodecType_HEVC, kVTProfileLevel_HEVC_Main_AutoLevel)
        }
        var session: VTCompressionSession?
        let status = VTCompressionSessionCreate(
            allocator: kCFAllocatorDefault, width: Int32(configuration.width), height: Int32(configuration.height),
            codecType: codecType, encoderSpecification: specification as CFDictionary,
            imageBufferAttributes: nil, compressedDataAllocator: nil, outputCallback: nil, refcon: nil,
            compressionSessionOut: &session)
        guard status == noErr, let session else { throw .sessionCreationFailed(status: status) }
        self.session = session

        func set(_ key: CFString, _ value: CFTypeRef, required: Bool = true) throws(VideoEncoderError) {
            let status = VTSessionSetProperty(session, key: key, value: value)
            if status != noErr && required {
                VTCompressionSessionInvalidate(session)
                self.session = nil
                throw .propertyFailed(key: key as String, status: status)
            }
        }
        try set(kVTCompressionPropertyKey_RealTime, kCFBooleanTrue)
        try set(kVTCompressionPropertyKey_AllowFrameReordering, kCFBooleanFalse)
        try set(kVTCompressionPropertyKey_ProfileLevel, profile)
        // `DataRateLimits` is not set: both low-latency encoders accept it and then ignore it
        // (byte-identical output with and without, docs/M4-DESIGN.md §15).
        try set(kVTCompressionPropertyKey_AverageBitRate, configuration.bitrate as CFNumber)
        try set(kVTCompressionPropertyKey_ExpectedFrameRate, configuration.fps as CFNumber)
        // No periodic keyframes: one at the start, then only when the client asks.
        try set(kVTCompressionPropertyKey_MaxKeyFrameInterval, Int32.max as CFNumber, required: false)
        // The next two are refused (-12900) by the low-latency HEVC encoder, the first by H.264's too.
        try set(kVTCompressionPropertyKey_PrioritizeEncodingSpeedOverQuality, kCFBooleanTrue, required: false)
        try set(kVTCompressionPropertyKey_MaxFrameDelayCount, 0 as CFNumber, required: false)
        try set(kVTCompressionPropertyKey_ColorPrimaries, kCVImageBufferColorPrimaries_ITU_R_709_2, required: false)
        try set(kVTCompressionPropertyKey_TransferFunction, kCVImageBufferTransferFunction_ITU_R_709_2, required: false)
        try set(kVTCompressionPropertyKey_YCbCrMatrix, kCVImageBufferYCbCrMatrix_ITU_R_709_2, required: false)
        VTCompressionSessionPrepareToEncodeFrames(session)
    }

    /// Changes the target average bitrate of the running encoder. The output follows within about
    /// half a second; no keyframe is produced.
    public func setBitrate(_ bitsPerSecond: Int) throws(VideoEncoderError) {
        guard let session else { throw .invalidated }
        let bitrate = max(bitsPerSecond, 1)
        let status = VTSessionSetProperty(session, key: kVTCompressionPropertyKey_AverageBitRate, value: bitrate as CFNumber)
        guard status == noErr else {
            throw .propertyFailed(key: kVTCompressionPropertyKey_AverageBitRate as String, status: status)
        }
        configuration.bitrate = bitrate
    }

    /// Tells the running encoder how many frames a second to expect, so its per-frame budget
    /// matches what capture delivers. No keyframe is produced.
    public func setFrameRate(_ fps: Int) throws(VideoEncoderError) {
        guard let session else { throw .invalidated }
        let fps = max(fps, 1)
        let status = VTSessionSetProperty(session, key: kVTCompressionPropertyKey_ExpectedFrameRate, value: fps as CFNumber)
        guard status == noErr else {
            throw .propertyFailed(key: kVTCompressionPropertyKey_ExpectedFrameRate as String, status: status)
        }
        configuration.fps = fps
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
        let codec = configuration.codec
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
                onOutput(.frame(try EncodedFrame(encoderOutput: sampleBuffer, codec: codec)))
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

@available(*, deprecated, renamed: "VideoEncoder")
public typealias H264Encoder = VideoEncoder
