import CoreMedia
import CoreVideo
import Foundation
import Synchronization
import VideoToolbox
@testable import RDMedia

enum VideoTestSupport {
    /// A `420v` buffer with a pattern that changes with `index`, so successive frames differ.
    static func makePixelBuffer(width: Int, height: Int, index: Int) -> CVPixelBuffer {
        var buffer: CVPixelBuffer?
        let attributes: [CFString: Any] = [kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary]
        CVPixelBufferCreate(
            kCFAllocatorDefault, width, height, kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
            attributes as CFDictionary, &buffer)
        let pixelBuffer = buffer!
        CVPixelBufferLockBaseAddress(pixelBuffer, [])
        defer { CVPixelBufferUnlockBaseAddress(pixelBuffer, []) }
        for plane in 0..<2 {
            let base = CVPixelBufferGetBaseAddressOfPlane(pixelBuffer, plane)!.assumingMemoryBound(to: UInt8.self)
            let rowBytes = CVPixelBufferGetBytesPerRowOfPlane(pixelBuffer, plane)
            let rows = CVPixelBufferGetHeightOfPlane(pixelBuffer, plane)
            for row in 0..<rows {
                for column in 0..<rowBytes {
                    base[row * rowBytes + column] =
                        plane == 0 ? UInt8(truncatingIfNeeded: 16 + (column + row + index * 7) % 200) : 128
                }
            }
        }
        return pixelBuffer
    }

    /// A `420v` buffer of luma noise around mid grey. Noise does not compress, so the encoder's
    /// output is as large as its rate control allows; the modest amplitude keeps the first
    /// keyframe from swamping a small budget.
    static func makeNoiseBuffer(width: Int, height: Int, rng: inout SplitMix64, mask: UInt64 = 0x0F0F_0F0F_0F0F_0F0F) -> CVPixelBuffer {
        let pixelBuffer = makePixelBuffer(width: width, height: height, index: 0)
        CVPixelBufferLockBaseAddress(pixelBuffer, [])
        defer { CVPixelBufferUnlockBaseAddress(pixelBuffer, []) }
        let base = CVPixelBufferGetBaseAddressOfPlane(pixelBuffer, 0)!.assumingMemoryBound(to: UInt64.self)
        let words = CVPixelBufferGetBytesPerRowOfPlane(pixelBuffer, 0) * CVPixelBufferGetHeightOfPlane(pixelBuffer, 0) / 8
        for index in 0..<words { base[index] = 0x6060_6060_6060_6060 &+ (rng.next() & mask) }
        return pixelBuffer
    }

    /// Encodes `count` synthetic frames and returns the encoder's outputs in order.
    static func encode(
        codec: VideoCodec = .h264, width: Int = 640, height: Int = 480, count: Int, forceKeyframeAt: Set<Int> = [],
        firstTimestamp: UInt64 = 1_000_000
    ) throws -> [VideoEncoder.Output] {
        let encoder = try VideoEncoder(configuration: .init(codec: codec, width: width, height: height, fps: 30))
        let outputs = Mutex<[VideoEncoder.Output]>([])
        for index in 0..<count {
            try encoder.encode(
                makePixelBuffer(width: width, height: height, index: index),
                timestamp: MediaTimestamp(microseconds: firstTimestamp + UInt64(index) * 33_333),
                forceKeyframe: forceKeyframeAt.contains(index)
            ) { output in
                outputs.withLock { $0.append(output) }
            }
        }
        encoder.finish()
        encoder.invalidate()
        return outputs.withLock { $0 }
    }

    static func frames(_ outputs: [VideoEncoder.Output]) -> [EncodedFrame] {
        var frames: [EncodedFrame] = []
        for output in outputs {
            if case .frame(var frame) = output {
                frame.frameID = UInt32(frames.count)
                frames.append(frame)
            }
        }
        return frames
    }

    /// Decodes sample buffers synchronously and returns the size of each decoded picture.
    static func decode(_ sampleBuffers: [CMSampleBuffer], format: CMFormatDescription) throws -> [CGSize] {
        var session: VTDecompressionSession?
        let status = VTDecompressionSessionCreate(
            allocator: kCFAllocatorDefault, formatDescription: format, decoderSpecification: nil,
            imageBufferAttributes: nil, outputCallback: nil, decompressionSessionOut: &session)
        guard status == noErr, let session else { throw VideoEncoderError.sessionCreationFailed(status: status) }
        defer { VTDecompressionSessionInvalidate(session) }
        let sizes = Mutex<[CGSize]>([])
        for sampleBuffer in sampleBuffers {
            let decodeStatus = VTDecompressionSessionDecodeFrame(
                session, sampleBuffer: sampleBuffer, flags: [], infoFlagsOut: nil
            ) { status, _, imageBuffer, _, _ in
                if status == noErr, let imageBuffer {
                    sizes.withLock { $0.append(CVImageBufferGetEncodedSize(imageBuffer)) }
                }
            }
            guard decodeStatus == noErr else { throw VideoEncoderError.encodeFailed(status: decodeStatus) }
        }
        VTDecompressionSessionWaitForAsynchronousFrames(session)
        return sizes.withLock { $0 }
    }
}
