/// Appends big-endian integers and raw bytes. Used for every hand-rolled binary layout on the wire.
public struct ByteWriter: Sendable {
    public private(set) var bytes: [UInt8]

    public init(capacity: Int = 0) {
        bytes = []
        bytes.reserveCapacity(capacity)
    }

    public mutating func write(_ value: UInt8) {
        bytes.append(value)
    }

    /// Writes any fixed-width integer in network byte order.
    public mutating func write<T: FixedWidthInteger>(_ value: T) {
        var shift = T.bitWidth
        while shift > 0 {
            shift -= 8
            bytes.append(UInt8(truncatingIfNeeded: value >> T(truncatingIfNeeded: shift)))
        }
    }

    public mutating func write(contentsOf other: some Sequence<UInt8>) {
        bytes.append(contentsOf: other)
    }
}

public enum ByteReaderError: Error, Equatable {
    /// Asked for more bytes than remain. Input from the network is untrusted, so this throws rather than traps.
    case truncated(needed: Int, remaining: Int)
}

/// Reads big-endian integers and raw bytes, throwing (never trapping) when the input runs out.
public struct ByteReader: Sendable {
    private let bytes: [UInt8]
    public private(set) var offset = 0

    public init(_ bytes: some Sequence<UInt8>) {
        self.bytes = Array(bytes)
    }

    public var remaining: Int { bytes.count - offset }

    public mutating func read<T: FixedWidthInteger>(_ type: T.Type = T.self) throws(ByteReaderError) -> T {
        let size = T.bitWidth / 8
        try require(size)
        var value: T = 0
        for index in 0..<size {
            value = (size == 1 ? 0 : value << 8) | T(truncatingIfNeeded: bytes[offset + index])
        }
        offset += size
        return value
    }

    public mutating func readBytes(_ count: Int) throws(ByteReaderError) -> [UInt8] {
        try require(count)
        defer { offset += count }
        return Array(bytes[offset..<(offset + count)])
    }

    public mutating func skip(_ count: Int) throws(ByteReaderError) {
        try require(count)
        offset += count
    }

    private func require(_ count: Int) throws(ByteReaderError) {
        guard count >= 0, count <= remaining else {
            throw .truncated(needed: count, remaining: remaining)
        }
    }
}
