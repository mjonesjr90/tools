import Foundation

public enum ClipboardCodecError: Error, Equatable {
    /// The body ends before what it announces. A superseded transfer looks like this.
    case truncated
    case unknownFormat(UInt8)
    /// No representations, or more than `maxRepresentations`.
    case badCount(Int)
    /// A representation is larger than the receiver's cap for its type.
    case tooLarge(ClipboardType)
    /// The same type twice, or two images.
    case duplicateType(ClipboardType)
    /// Text that is not UTF-8, or contains NUL.
    case invalidText
    case trailingBytes(Int)
    /// Every representation is of a type this build does not know.
    case unsupported
}

/// The body of a clipboard stream (docs/M7-DESIGN.md §3.2), big-endian:
/// `format u8 = 1 | reason u8 | sequence u32 | count u8 | count × (type u8, length u32, bytes)`.
public enum ClipboardCodec {
    public static let format: UInt8 = 1
    public static let headSize = 7
    public static let representationHeadSize = 5
    public static let maxRepresentations = 8

    public struct Head: Sendable, Equatable {
        public var sequence: UInt32
        public var reason: ClipboardTransfer.Reason
        public var count: Int
    }

    public static func encode(_ transfer: ClipboardTransfer) -> Data {
        let representations = transfer.content.representations
        var writer = ByteWriter(
            capacity: headSize + representations.reduce(0) { $0 + representationHeadSize + $1.data.count })
        writer.write(format)
        writer.write(transfer.reason.rawValue)
        writer.write(transfer.sequence)
        writer.write(UInt8(truncatingIfNeeded: representations.count))
        for representation in representations {
            writer.write(representation.type.rawValue)
            writer.write(UInt32(truncatingIfNeeded: representation.data.count))
            writer.write(contentsOf: representation.data)
        }
        return Data(writer.bytes)
    }

    /// Reads the first `headSize` bytes: enough to answer a transfer that is refused unread.
    public static func decodeHead(_ bytes: some Collection<UInt8>) throws(ClipboardCodecError) -> Head {
        guard bytes.count >= headSize else { throw .truncated }
        var reader = ByteReader(bytes.prefix(headSize))
        do {
            let format: UInt8 = try reader.read()
            guard format == Self.format else { throw ClipboardCodecError.unknownFormat(format) }
            let reason: UInt8 = try reader.read()
            let sequence: UInt32 = try reader.read()
            let count: UInt8 = try reader.read()
            // An unknown reason is treated as a copy.
            return Head(sequence: sequence, reason: ClipboardTransfer.Reason(rawValue: reason) ?? .copy, count: Int(count))
        } catch let error as ClipboardCodecError {
            throw error
        } catch {
            throw .truncated
        }
    }

    /// Decodes a whole body. Representations of unknown types are skipped by their length; every
    /// known one is checked against `limits` before its bytes are copied.
    public static func decode(_ data: Data, limits: ClipboardLimits) throws(ClipboardCodecError) -> ClipboardTransfer {
        let head = try decodeHead(data)
        guard (1...maxRepresentations).contains(head.count) else { throw .badCount(head.count) }
        var offset = data.startIndex + headSize
        var text: ClipboardContent.Representation?
        var rtf: ClipboardContent.Representation?
        var image: ClipboardContent.Representation?
        for _ in 0..<head.count {
            guard data.endIndex - offset >= representationHeadSize else { throw .truncated }
            let type = ClipboardType(rawValue: data[offset])
            let length =
                Int(data[offset + 1]) << 24 | Int(data[offset + 2]) << 16 | Int(data[offset + 3]) << 8
                | Int(data[offset + 4])
            offset += representationHeadSize
            guard length <= data.endIndex - offset else { throw .truncated }
            defer { offset += length }
            guard type.isKnown else { continue }
            guard length <= limits.limit(for: type) else { throw .tooLarge(type) }
            guard length > 0 else { continue }
            let representation = ClipboardContent.Representation(type: type, data: data.subdata(in: offset..<(offset + length)))
            switch type {
            case .text:
                guard text == nil else { throw .duplicateType(type) }
                guard !representation.data.contains(0), String(data: representation.data, encoding: .utf8) != nil else {
                    throw .invalidText
                }
                text = representation
            case .rtf:
                guard rtf == nil else { throw .duplicateType(type) }
                rtf = representation
            default:
                guard image == nil else { throw .duplicateType(type) }
                image = representation
            }
        }
        guard offset == data.endIndex else { throw .trailingBytes(data.endIndex - offset) }
        let representations = [text, rtf, image].compactMap { $0 }
        guard !representations.isEmpty else { throw .unsupported }
        return ClipboardTransfer(
            sequence: head.sequence, reason: head.reason, content: ClipboardContent(validated: representations))
    }
}
