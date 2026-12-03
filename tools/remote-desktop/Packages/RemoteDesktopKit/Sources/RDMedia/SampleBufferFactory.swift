import CoreMedia
import Foundation

public enum SampleBufferError: Error, Equatable {
    /// A keyframe arrived without usable parameter sets.
    case invalidParameterSets(status: Int32)
    /// A non-keyframe arrived before any keyframe, so there is nothing to describe its format.
    case missingFormatDescription
    case emptyPayload
    case blockBufferFailed(status: Int32)
    case sampleBufferFailed(status: Int32)
    /// The encoder's output could not be read.
    case unreadableEncoderOutput(status: Int32)
}

/// Turns received `EncodedFrame`s into `CMSampleBuffer`s a decoder or display layer accepts.
///
/// It remembers the format description built from the most recent keyframe's parameter sets,
/// so feed it frames in order. The codec is read from each frame (it travels in the frame
/// header), so a stream may switch between H.264 and HEVC at any keyframe.
public struct SampleBufferFactory {
    /// The codec of the current format, once a keyframe has been seen.
    public private(set) var codec: VideoCodec?
    /// The current format, once a keyframe has been seen.
    public private(set) var formatDescription: CMFormatDescription?
    private var parameterSets: [Data] = []

    public init() {}

    /// Video dimensions of the current format, if known.
    public var dimensions: (width: Int, height: Int)? {
        guard let formatDescription else { return nil }
        let size = CMVideoFormatDescriptionGetDimensions(formatDescription)
        return (Int(size.width), Int(size.height))
    }

    /// - Parameter displayImmediately: Mark the sample for display as soon as it is decoded,
    ///   ignoring its timestamp. This is what a live stream wants.
    public mutating func makeSampleBuffer(
        from frame: EncodedFrame, displayImmediately: Bool = true
    ) throws(SampleBufferError) -> CMSampleBuffer {
        guard !frame.payload.isEmpty else { throw .emptyPayload }
        if !frame.parameterSets.isEmpty,
            frame.codec != codec || frame.parameterSets != parameterSets || formatDescription == nil
        {
            formatDescription = try Self.makeFormatDescription(codec: frame.codec, parameterSets: frame.parameterSets)
            parameterSets = frame.parameterSets
            codec = frame.codec
        }
        // A frame of another codec than the format describes can only be decoded from its keyframe on.
        guard frame.codec == codec else { throw .missingFormatDescription }
        guard let formatDescription else { throw .missingFormatDescription }

        let blockBuffer = try Self.makeBlockBuffer(copying: frame.payload)
        var timing = CMSampleTimingInfo(
            duration: .invalid,
            presentationTimeStamp: CMTime(value: CMTimeValue(clamping: frame.captureTimestamp.microseconds), timescale: 1_000_000),
            decodeTimeStamp: .invalid)
        var sampleSize = frame.payload.count
        var sampleBuffer: CMSampleBuffer?
        let status = CMSampleBufferCreateReady(
            allocator: kCFAllocatorDefault, dataBuffer: blockBuffer, formatDescription: formatDescription,
            sampleCount: 1, sampleTimingEntryCount: 1, sampleTimingArray: &timing, sampleSizeEntryCount: 1,
            sampleSizeArray: &sampleSize, sampleBufferOut: &sampleBuffer)
        guard status == noErr, let sampleBuffer else { throw .sampleBufferFailed(status: status) }

        if let attachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: true),
            CFArrayGetCount(attachments) > 0
        {
            let dictionary = unsafeBitCast(CFArrayGetValueAtIndex(attachments, 0), to: CFMutableDictionary.self)
            func set(_ key: CFString, _ value: Bool) {
                CFDictionarySetValue(
                    dictionary, Unmanaged.passUnretained(key).toOpaque(),
                    Unmanaged.passUnretained(value ? kCFBooleanTrue : kCFBooleanFalse).toOpaque())
            }
            if displayImmediately { set(kCMSampleAttachmentKey_DisplayImmediately, true) }
            if !frame.isKeyframe {
                set(kCMSampleAttachmentKey_NotSync, true)
                set(kCMSampleAttachmentKey_DependsOnOthers, true)
            }
        }
        return sampleBuffer
    }

    static func makeFormatDescription(
        codec: VideoCodec, parameterSets: [Data]
    ) throws(SampleBufferError) -> CMFormatDescription {
        // H.264: SPS, PPS. HEVC: VPS, SPS, PPS.
        let minimum = codec == .h264 ? 2 : 3
        guard parameterSets.count >= minimum, parameterSets.allSatisfy({ !$0.isEmpty }) else {
            throw .invalidParameterSets(status: 0)
        }
        // The C API wants parallel arrays of pointers and sizes, valid for the call.
        let buffers = parameterSets.map { Array($0) }
        var description: CMFormatDescription?
        var status: OSStatus = noErr
        func descend(_ index: Int, _ pointers: inout [UnsafePointer<UInt8>]) {
            if index == buffers.count {
                let sizes = buffers.map(\.count)
                switch codec {
                case .h264:
                    status = CMVideoFormatDescriptionCreateFromH264ParameterSets(
                        allocator: kCFAllocatorDefault, parameterSetCount: buffers.count,
                        parameterSetPointers: pointers, parameterSetSizes: sizes, nalUnitHeaderLength: 4,
                        formatDescriptionOut: &description)
                case .hevc:
                    status = CMVideoFormatDescriptionCreateFromHEVCParameterSets(
                        allocator: kCFAllocatorDefault, parameterSetCount: buffers.count,
                        parameterSetPointers: pointers, parameterSetSizes: sizes, nalUnitHeaderLength: 4,
                        extensions: nil, formatDescriptionOut: &description)
                }
                return
            }
            buffers[index].withUnsafeBufferPointer { buffer in
                // Non-empty was checked above, so there is a base address.
                pointers.append(buffer.baseAddress!)
                descend(index + 1, &pointers)
            }
        }
        var pointers: [UnsafePointer<UInt8>] = []
        descend(0, &pointers)
        guard status == noErr, let description else { throw .invalidParameterSets(status: status) }
        return description
    }

    private static func makeBlockBuffer(copying data: Data) throws(SampleBufferError) -> CMBlockBuffer {
        var blockBuffer: CMBlockBuffer?
        var status = CMBlockBufferCreateWithMemoryBlock(
            allocator: kCFAllocatorDefault, memoryBlock: nil, blockLength: data.count,
            blockAllocator: kCFAllocatorDefault, customBlockSource: nil, offsetToData: 0,
            dataLength: data.count, flags: kCMBlockBufferAssureMemoryNowFlag, blockBufferOut: &blockBuffer)
        guard status == noErr, let blockBuffer else { throw .blockBufferFailed(status: status) }
        status = data.withUnsafeBytes { bytes in
            CMBlockBufferReplaceDataBytes(
                with: bytes.baseAddress!, blockBuffer: blockBuffer, offsetIntoDestination: 0, dataLength: data.count)
        }
        guard status == noErr else { throw .blockBufferFailed(status: status) }
        return blockBuffer
    }
}

extension EncodedFrame {
    /// Reads one frame out of a VideoToolbox encoder's output.
    ///
    /// `streamID`, `epoch` and `frameID` are left at their defaults; `AgentSession` stamps them
    /// when it sends the frame.
    public init(encoderOutput sampleBuffer: CMSampleBuffer, codec: VideoCodec = .h264) throws(SampleBufferError) {
        guard let dataBuffer = CMSampleBufferGetDataBuffer(sampleBuffer) else {
            throw .unreadableEncoderOutput(status: 0)
        }
        let length = CMBlockBufferGetDataLength(dataBuffer)
        guard length > 0 else { throw .emptyPayload }
        var payload = Data(count: length)
        let copyStatus = payload.withUnsafeMutableBytes { bytes in
            CMBlockBufferCopyDataBytes(dataBuffer, atOffset: 0, dataLength: length, destination: bytes.baseAddress!)
        }
        guard copyStatus == noErr else { throw .unreadableEncoderOutput(status: copyStatus) }

        // A sample is a sync sample (keyframe) unless it is marked otherwise.
        var isKeyframe = true
        if let attachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false)
            as? [[CFString: Any]], let first = attachments.first
        {
            isKeyframe = !((first[kCMSampleAttachmentKey_NotSync] as? Bool) ?? false)
        }

        var parameterSets: [Data] = []
        if isKeyframe {
            guard let format = CMSampleBufferGetFormatDescription(sampleBuffer) else {
                throw .unreadableEncoderOutput(status: 0)
            }
            parameterSets = try Self.parameterSets(of: format, codec: codec)
        }

        let time = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
        let microseconds = time.isValid ? CMTimeConvertScale(time, timescale: 1_000_000, method: .default).value : 0
        self.init(
            captureTimestamp: MediaTimestamp(microseconds: UInt64(max(microseconds, 0))), isKeyframe: isKeyframe,
            parameterSets: parameterSets, payload: payload, codec: codec)
    }

    static func parameterSets(of format: CMFormatDescription, codec: VideoCodec) throws(SampleBufferError) -> [Data] {
        func set(at index: Int, pointer: UnsafeMutablePointer<UnsafePointer<UInt8>?>?, size: UnsafeMutablePointer<Int>?,
                 count: UnsafeMutablePointer<Int>?) -> OSStatus {
            switch codec {
            case .h264:
                CMVideoFormatDescriptionGetH264ParameterSetAtIndex(
                    format, parameterSetIndex: index, parameterSetPointerOut: pointer, parameterSetSizeOut: size,
                    parameterSetCountOut: count, nalUnitHeaderLengthOut: nil)
            case .hevc:
                CMVideoFormatDescriptionGetHEVCParameterSetAtIndex(
                    format, parameterSetIndex: index, parameterSetPointerOut: pointer, parameterSetSizeOut: size,
                    parameterSetCountOut: count, nalUnitHeaderLengthOut: nil)
            }
        }
        var count = 0
        var status = set(at: 0, pointer: nil, size: nil, count: &count)
        guard status == noErr, count > 0 else { throw .unreadableEncoderOutput(status: status) }
        var sets: [Data] = []
        for index in 0..<count {
            var pointer: UnsafePointer<UInt8>?
            var size = 0
            status = set(at: index, pointer: &pointer, size: &size, count: nil)
            guard status == noErr, let pointer, size > 0 else { throw .unreadableEncoderOutput(status: status) }
            sets.append(Data(bytes: pointer, count: size))
        }
        return sets
    }
}
