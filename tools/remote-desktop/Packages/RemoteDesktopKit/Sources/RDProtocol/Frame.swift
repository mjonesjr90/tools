/// The wire protocol version. Bumped on any incompatible change; negotiated in the handshake.
public let protocolVersion: UInt16 = 1

/// What a frame carries. Raw values are on the wire, so never reuse or renumber one.
public enum MessageKind: UInt8, Sendable, CaseIterable {
    case control = 0x01
    case input = 0x02
    case clipboard = 0x03
    case file = 0x04
    case displayList = 0x05
}

/// One framed message: `kind` (1 byte) + payload length (4 bytes, big-endian) + payload.
public struct Frame: Sendable, Equatable {
    public static let headerSize = 5
    /// Upper bound on a single frame's payload, so a corrupt length can't make us allocate gigabytes.
    public static let maxPayloadSize = 16 * 1024 * 1024

    public var kind: MessageKind
    public var payload: [UInt8]

    public init(kind: MessageKind, payload: [UInt8]) {
        self.kind = kind
        self.payload = payload
    }

    public func encoded() -> [UInt8] {
        var bytes: [UInt8] = []
        bytes.reserveCapacity(Self.headerSize + payload.count)
        bytes.append(kind.rawValue)
        let length = UInt32(payload.count)
        bytes.append(contentsOf: [
            UInt8(truncatingIfNeeded: length >> 24),
            UInt8(truncatingIfNeeded: length >> 16),
            UInt8(truncatingIfNeeded: length >> 8),
            UInt8(truncatingIfNeeded: length),
        ])
        bytes.append(contentsOf: payload)
        return bytes
    }
}

public enum FrameDecodingError: Error, Equatable {
    case unknownKind(UInt8)
    case payloadTooLarge(Int)
}

/// Accumulates bytes from a stream and yields complete frames.
public struct FrameDecoder: Sendable {
    private var buffer: [UInt8] = []

    public init() {}

    /// Appends `bytes` and returns every frame that is now complete, in order.
    public mutating func append(_ bytes: some Sequence<UInt8>) throws(FrameDecodingError) -> [Frame] {
        buffer.append(contentsOf: bytes)
        var frames: [Frame] = []
        var offset = 0
        while buffer.count - offset >= Frame.headerSize {
            let rawKind = buffer[offset]
            guard let kind = MessageKind(rawValue: rawKind) else {
                throw .unknownKind(rawKind)
            }
            let length = Int(buffer[offset + 1]) << 24 | Int(buffer[offset + 2]) << 16
                | Int(buffer[offset + 3]) << 8 | Int(buffer[offset + 4])
            guard length <= Frame.maxPayloadSize else {
                throw .payloadTooLarge(length)
            }
            let end = offset + Frame.headerSize + length
            guard buffer.count >= end else { break }
            frames.append(Frame(kind: kind, payload: Array(buffer[(offset + Frame.headerSize)..<end])))
            offset = end
        }
        buffer.removeFirst(offset)
        return frames
    }
}
