import Foundation

public enum VideoFrameError: Error, Equatable {
    /// Fewer bytes than the layout requires.
    case truncated
    /// `headerSize` is smaller than the version-1 header.
    case invalidHeaderSize(Int)
    /// The lengths in the header don't add up to the bytes received.
    case lengthMismatch
    /// The parameter-set section is malformed.
    case invalidParameterSets
    /// Too much to describe in the header's length fields.
    case tooLarge
    /// The codec bits in `flags` hold a value this build cannot decode.
    case unsupportedCodec(UInt8)
}

/// The fixed header at the start of every video frame on the wire. All integers are big-endian.
///
/// ```
/// offset size field
///   0     1   headerSize          24 in version 1; readers skip any extra bytes
///   1     1   flags               bit 0 keyframe, bit 1 has parameter sets,
///                                 bits 4–5 codec (0 H.264, 1 HEVC; M4)
///   2     1   streamID
///   3     1   epoch
///   4     4   frameID
///   8     8   captureTimestamp    microseconds, agent host clock
///  16     2   parameterSetsLength bytes in the section that follows the header; 0 if absent
///  18     2   reserved            0
///  20     4   payloadLength       AVCC bytes
/// ```
///
/// The parameter-set section, when present, is `count (u8)` then `length (u16) + bytes` per set.
/// The AVCC payload follows it.
public struct VideoFrameHeader: Sendable, Equatable {
    /// The size of the version-1 header.
    public static let size = 24

    public struct Flags: OptionSet, Sendable {
        public let rawValue: UInt8
        public init(rawValue: UInt8) { self.rawValue = rawValue }

        public static let keyframe = Flags(rawValue: 1 << 0)
        public static let hasParameterSets = Flags(rawValue: 1 << 1)
        /// Bits 4–5: the codec. `0` H.264 (all a pre-M4 sender writes), `1` HEVC, `2–3` reserved.
        public static let codecMask = Flags(rawValue: 0x30)

        public init(codec: VideoCodec) {
            switch codec {
            case .h264: self = []
            case .hevc: self = Flags(rawValue: 1 << 4)
            }
        }

        /// The codec in bits 4–5, or `nil` for a reserved value.
        public var codec: VideoCodec? {
            switch (rawValue & Flags.codecMask.rawValue) >> 4 {
            case 0: .h264
            case 1: .hevc
            default: nil
            }
        }
    }

    /// Bytes from the start of the header to the start of the parameter-set section.
    public var headerSize: Int
    public var flags: Flags
    public var streamID: UInt8
    public var epoch: UInt8
    public var frameID: UInt32
    public var captureTimestamp: MediaTimestamp
    public var parameterSetsLength: Int
    public var payloadLength: Int

    /// The size of a whole frame on the wire, as this header describes it.
    public var totalLength: Int { headerSize + parameterSetsLength + payloadLength }

    public func encoded() -> Data {
        var data = Data(capacity: Self.size)
        data.append(UInt8(Self.size))
        data.append(flags.rawValue)
        data.append(streamID)
        data.append(epoch)
        data.appendBigEndian(frameID)
        data.appendBigEndian(captureTimestamp.microseconds)
        data.appendBigEndian(UInt16(parameterSetsLength))
        data.appendBigEndian(UInt16(0))
        data.appendBigEndian(UInt32(payloadLength))
        return data
    }

    /// Parses the header at the start of `data`. Throws, never traps, on malformed input.
    public init(parsing data: Data) throws(VideoFrameError) {
        guard data.count >= Self.size else { throw .truncated }
        let base = data.startIndex
        let declaredSize = Int(data[base])
        guard declaredSize >= Self.size else { throw .invalidHeaderSize(declaredSize) }
        headerSize = declaredSize
        flags = Flags(rawValue: data[base + 1])
        streamID = data[base + 2]
        epoch = data[base + 3]
        frameID = data.bigEndian(UInt32.self, at: base + 4)
        captureTimestamp = MediaTimestamp(microseconds: data.bigEndian(UInt64.self, at: base + 8))
        parameterSetsLength = Int(data.bigEndian(UInt16.self, at: base + 16))
        payloadLength = Int(data.bigEndian(UInt32.self, at: base + 20))
    }

    public init(
        flags: Flags, streamID: UInt8, epoch: UInt8, frameID: UInt32, captureTimestamp: MediaTimestamp,
        parameterSetsLength: Int, payloadLength: Int
    ) {
        headerSize = Self.size
        self.flags = flags
        self.streamID = streamID
        self.epoch = epoch
        self.frameID = frameID
        self.captureTimestamp = captureTimestamp
        self.parameterSetsLength = parameterSetsLength
        self.payloadLength = payloadLength
    }
}

/// Converts between `EncodedFrame` and its bytes on the wire.
public enum VideoFrameCoding {
    /// The largest frame a receiver accepts. A 4K keyframe is well under this.
    public static let maxFrameSize = 8 * 1024 * 1024

    /// The header and parameter-set section for `frame`. The frame's `payload` follows it
    /// unchanged, so the sender can pass the payload along without copying it.
    public static func encodePrefix(of frame: EncodedFrame) throws(VideoFrameError) -> Data {
        let section = try encodeParameterSets(frame.parameterSets)
        guard section.count <= Int(UInt16.max), frame.payload.count <= Int(UInt32.max) else { throw .tooLarge }
        var flags = VideoFrameHeader.Flags(codec: frame.codec)
        if frame.isKeyframe { flags.insert(.keyframe) }
        if !section.isEmpty { flags.insert(.hasParameterSets) }
        let header = VideoFrameHeader(
            flags: flags, streamID: frame.streamID, epoch: frame.epoch, frameID: frame.frameID,
            captureTimestamp: frame.captureTimestamp, parameterSetsLength: section.count,
            payloadLength: frame.payload.count)
        return header.encoded() + section
    }

    /// The whole frame: prefix followed by payload.
    public static func encode(_ frame: EncodedFrame) throws(VideoFrameError) -> Data {
        try encodePrefix(of: frame) + frame.payload
    }

    /// Parses a whole frame. `data` must be exactly one frame, which is what a frame stream holds
    /// between its `StreamKind` byte and its FIN.
    public static func decode(_ data: Data) throws(VideoFrameError) -> EncodedFrame {
        let header = try VideoFrameHeader(parsing: data)
        guard let codec = header.flags.codec else {
            throw .unsupportedCodec((header.flags.rawValue & VideoFrameHeader.Flags.codecMask.rawValue) >> 4)
        }
        guard data.count >= header.headerSize else { throw .truncated }
        guard header.totalLength == data.count else { throw .lengthMismatch }
        guard header.flags.contains(.hasParameterSets) == (header.parameterSetsLength > 0) else {
            throw .invalidParameterSets
        }
        let sectionStart = data.startIndex + header.headerSize
        let payloadStart = sectionStart + header.parameterSetsLength
        let parameterSets = try decodeParameterSets(data[sectionStart..<payloadStart])
        return EncodedFrame(
            streamID: header.streamID, epoch: header.epoch, frameID: header.frameID,
            captureTimestamp: header.captureTimestamp, isKeyframe: header.flags.contains(.keyframe),
            parameterSets: parameterSets,
            // A fresh `Data` so consumers get zero-based indices.
            payload: Data(data[payloadStart...]), codec: codec)
    }

    static func encodeParameterSets(_ sets: [Data]) throws(VideoFrameError) -> Data {
        guard !sets.isEmpty else { return Data() }
        guard sets.count <= Int(UInt8.max) else { throw .tooLarge }
        var section = Data([UInt8(sets.count)])
        for set in sets {
            guard set.count <= Int(UInt16.max) else { throw .tooLarge }
            section.appendBigEndian(UInt16(set.count))
            section.append(set)
        }
        return section
    }

    static func decodeParameterSets(_ section: Data) throws(VideoFrameError) -> [Data] {
        guard !section.isEmpty else { return [] }
        var offset = section.startIndex
        let count = Int(section[offset])
        offset += 1
        var sets: [Data] = []
        sets.reserveCapacity(count)
        for _ in 0..<count {
            guard section.endIndex - offset >= 2 else { throw .invalidParameterSets }
            let length = Int(section.bigEndian(UInt16.self, at: offset))
            offset += 2
            guard section.endIndex - offset >= length else { throw .invalidParameterSets }
            sets.append(Data(section[offset..<(offset + length)]))
            offset += length
        }
        guard offset == section.endIndex, !sets.isEmpty else { throw .invalidParameterSets }
        return sets
    }
}

extension Data {
    mutating func appendBigEndian<T: FixedWidthInteger>(_ value: T) {
        var shift = T.bitWidth
        while shift > 0 {
            shift -= 8
            append(UInt8(truncatingIfNeeded: value >> T(truncatingIfNeeded: shift)))
        }
    }

    /// Reads an integer at an absolute index. The caller has checked the bounds.
    func bigEndian<T: FixedWidthInteger>(_: T.Type, at index: Int) -> T {
        var value: T = 0
        for offset in 0..<(T.bitWidth / 8) {
            value = (value << 8) | T(truncatingIfNeeded: self[index + offset])
        }
        return value
    }
}
