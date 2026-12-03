import Testing
@testable import RDProtocol

@Suite struct BytesTests {
    @Test func integersAreBigEndian() {
        var writer = ByteWriter()
        writer.write(UInt8(0xAB))
        writer.write(UInt16(0x0102))
        writer.write(UInt32(0x0304_0506))
        writer.write(UInt64(0x0708_090A_0B0C_0D0E))
        #expect(writer.bytes == [0xAB, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14])
    }

    @Test func roundTrip() throws {
        var writer = ByteWriter()
        writer.write(UInt8.max)
        writer.write(UInt16.max - 1)
        writer.write(UInt32.max - 2)
        writer.write(UInt64.max - 3)
        writer.write(contentsOf: [1, 2, 3])

        var reader = ByteReader(writer.bytes)
        #expect(try reader.read(UInt8.self) == .max)
        #expect(try reader.read(UInt16.self) == .max - 1)
        #expect(try reader.read(UInt32.self) == .max - 2)
        #expect(try reader.read(UInt64.self) == .max - 3)
        #expect(try reader.readBytes(3) == [1, 2, 3])
        #expect(reader.remaining == 0)
    }

    @Test func truncatedInputThrowsInsteadOfTrapping() {
        var reader = ByteReader([1, 2, 3])
        #expect(throws: ByteReaderError.truncated(needed: 4, remaining: 3)) {
            _ = try reader.read(UInt32.self)
        }
        #expect(throws: ByteReaderError.truncated(needed: 4, remaining: 3)) {
            _ = try reader.readBytes(4)
        }
        #expect(throws: ByteReaderError.truncated(needed: -1, remaining: 3)) {
            _ = try reader.readBytes(-1)
        }
        // A failed read consumes nothing.
        #expect(reader.offset == 0)
    }

    @Test func skip() throws {
        var reader = ByteReader([1, 2, 3, 4])
        try reader.skip(3)
        #expect(try reader.read(UInt8.self) == 4)
        #expect(throws: ByteReaderError.self) { try reader.skip(1) }
    }
}
