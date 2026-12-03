/// The newest wire protocol version this build speaks. Bumped on any incompatible change;
/// the actual version for a session is negotiated in the handshake.
public let protocolVersion: UInt16 = 1

/// The oldest wire protocol version this build still accepts.
public let minSupportedProtocolVersion: UInt16 = 1

/// What a frame carries. Raw values are on the wire, so never reuse or renumber one.
/// `0x06` (video) and `0x07` (audio) are reserved for the TCP + UDP fallback transport.
public enum MessageKind: UInt8, Sendable, CaseIterable {
    case control = 0x01
    case input = 0x02
    case clipboard = 0x03
    case file = 0x04
    case displayList = 0x05
}

/// One framed message: kind (1 byte) + payload length (4 bytes, big-endian) + payload.
///
/// The kind is kept as a raw byte so that a frame of a kind this build doesn't know still
/// decodes. Readers skip those frames instead of failing the stream.
public struct Frame: Sendable, Equatable {
    public static let headerSize = 5
    /// Absolute ceiling on a single frame's payload. Individual decoders usually set a lower limit.
    public static let maxPayloadSize = 16 * 1024 * 1024

    public var rawKind: UInt8
    public var payload: [UInt8]

    /// The kind, or `nil` if the peer sent one this build doesn't know.
    public var kind: MessageKind? { MessageKind(rawValue: rawKind) }

    public init(kind: MessageKind, payload: [UInt8]) {
        self.rawKind = kind.rawValue
        self.payload = payload
    }

    public init(rawKind: UInt8, payload: [UInt8]) {
        self.rawKind = rawKind
        self.payload = payload
    }

    public func encoded() -> [UInt8] {
        var writer = ByteWriter(capacity: Self.headerSize + payload.count)
        writer.write(rawKind)
        writer.write(UInt32(payload.count))
        writer.write(contentsOf: payload)
        return writer.bytes
    }
}

public enum FrameDecodingError: Error, Equatable {
    case payloadTooLarge(Int)
}

/// Accumulates bytes from a stream and yields complete frames.
public struct FrameDecoder: Sendable {
    /// The default limit suits control messages, which are small JSON documents.
    public static let defaultMaxPayloadSize = 64 * 1024

    public let maxPayloadSize: Int
    private var buffer: [UInt8] = []

    /// - Parameter maxPayloadSize: A frame announcing a larger payload fails the stream, so a corrupt
    ///   or hostile length can't make us buffer without bound. Clamped to `Frame.maxPayloadSize`.
    public init(maxPayloadSize: Int = FrameDecoder.defaultMaxPayloadSize) {
        self.maxPayloadSize = min(max(maxPayloadSize, 0), Frame.maxPayloadSize)
    }

    /// Bytes received that don't yet form a complete frame.
    public var bufferedByteCount: Int { buffer.count }

    /// Appends `bytes` and returns every frame that is now complete, in order.
    public mutating func append(_ bytes: some Sequence<UInt8>) throws(FrameDecodingError) -> [Frame] {
        buffer.append(contentsOf: bytes)
        var frames: [Frame] = []
        var offset = 0
        while buffer.count - offset >= Frame.headerSize {
            let length = Int(buffer[offset + 1]) << 24 | Int(buffer[offset + 2]) << 16
                | Int(buffer[offset + 3]) << 8 | Int(buffer[offset + 4])
            guard length <= maxPayloadSize else {
                throw .payloadTooLarge(length)
            }
            let end = offset + Frame.headerSize + length
            guard buffer.count >= end else { break }
            frames.append(Frame(rawKind: buffer[offset], payload: Array(buffer[(offset + Frame.headerSize)..<end])))
            offset = end
        }
        buffer.removeFirst(offset)
        return frames
    }
}
