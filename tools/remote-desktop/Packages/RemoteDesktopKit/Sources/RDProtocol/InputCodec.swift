public enum InputCodecError: Error, Equatable {
    /// The frame is not of kind `.input`.
    case notInputFrame(rawKind: UInt8)
    /// The payload ends before the fields its type needs.
    case truncated
    /// A field holds a value that is not allowed (a non-finite float, an unknown phase, bad UTF-8…).
    case malformed(String)
}

/// The binary layout of the input stream: one event per `Frame(kind: .input)`.
///
/// Every payload starts with `type: u8` and `seq: u32`. Integers are big-endian; floats are
/// `Float32` bit patterns. A decoder ignores bytes after the fields it knows, and returns `nil` for
/// a type it doesn't know, so both events and the event list can grow.
public enum InputCodec {
    /// The longest `text` event, in UTF-8 bytes.
    public static let maxTextBytes = 256
    /// What `FrameDecoder` should allow on the input stream.
    public static let maxPayloadSize = 1024

    enum EventType: UInt8 {
        case moveRelative = 0x01
        case moveAbsolute = 0x02
        case button = 0x03
        case scroll = 0x04
        case key = 0x05
        case text = 0x06
        case releaseAll = 0x07
        case cursor = 0x81
    }

    /// Non-finite floats are sent as 0. Text longer than `maxTextBytes` is cut at a character boundary.
    public static func encode(_ event: InputEvent, seq: UInt32) -> Frame {
        var writer = ByteWriter(capacity: 16)
        func header(_ type: EventType, _ writer: inout ByteWriter) {
            writer.write(type.rawValue)
            writer.write(seq)
        }
        switch event {
        case .moveRelative(let dx, let dy):
            header(.moveRelative, &writer)
            writer.write(bits(dx))
            writer.write(bits(dy))
        case .moveAbsolute(let epoch, let x, let y):
            header(.moveAbsolute, &writer)
            writer.write(epoch)
            writer.write(x)
            writer.write(y)
        case .button(let button, let down, let clickCount):
            header(.button, &writer)
            writer.write(button.rawValue)
            writer.write(UInt8(down ? 1 : 0))
            writer.write(clickCount)
        case .scroll(let dx, let dy, let phase, let momentum, let lineUnits):
            header(.scroll, &writer)
            writer.write(bits(dx))
            writer.write(bits(dy))
            writer.write(phase.rawValue)
            writer.write(momentum.rawValue)
            writer.write(UInt8(lineUnits ? 1 : 0))
        case .key(let code, let action):
            header(.key, &writer)
            writer.write(code.rawValue)
            writer.write(action.rawValue)
        case .text(let text):
            header(.text, &writer)
            let utf8 = Array(clipped(text).utf8)
            writer.write(UInt16(utf8.count))
            writer.write(contentsOf: utf8)
        case .releaseAll:
            header(.releaseAll, &writer)
        }
        return Frame(kind: .input, payload: writer.bytes)
    }

    public static func encode(_ report: CursorReport) -> Frame {
        var writer = ByteWriter(capacity: 14)
        writer.write(EventType.cursor.rawValue)
        writer.write(report.ackSeq)
        writer.write(report.displayID)
        writer.write(report.x)
        writer.write(report.y)
        writer.write(UInt8((report.visible ? 1 : 0) | (report.onStreamedDisplay ? 2 : 0)))
        return Frame(kind: .input, payload: writer.bytes)
    }

    /// - Returns: `nil` for an event type this build doesn't know (skip it), including agent → client types.
    public static func decodeEvent(_ frame: Frame) throws(InputCodecError) -> (seq: UInt32, event: InputEvent)? {
        guard frame.kind == .input else { throw .notInputFrame(rawKind: frame.rawKind) }
        var reader = ByteReader(frame.payload)
        do {
            let rawType: UInt8 = try reader.read()
            let seq: UInt32 = try reader.read()
            guard let type = EventType(rawValue: rawType) else { return nil }
            switch type {
            case .moveRelative:
                return (seq, .moveRelative(dx: try float(&reader), dy: try float(&reader)))
            case .moveAbsolute:
                return (seq, .moveAbsolute(epoch: try reader.read(), x: try reader.read(), y: try reader.read()))
            case .button:
                let button: UInt8 = try reader.read()
                let down: UInt8 = try reader.read()
                return (seq, .button(MouseButton(rawValue: button), down: down != 0, clickCount: try reader.read()))
            case .scroll:
                let dx = try float(&reader)
                let dy = try float(&reader)
                let rawPhase: UInt8 = try reader.read()
                let rawMomentum: UInt8 = try reader.read()
                let flags: UInt8 = try reader.read()
                guard let phase = ScrollPhase(rawValue: rawPhase) else { throw InputCodecError.malformed("scroll phase \(rawPhase)") }
                guard let momentum = MomentumPhase(rawValue: rawMomentum) else {
                    throw InputCodecError.malformed("momentum phase \(rawMomentum)")
                }
                return (seq, .scroll(dx: dx, dy: dy, phase: phase, momentum: momentum, lineUnits: flags & 1 != 0))
            case .key:
                let code: UInt16 = try reader.read()
                let rawAction: UInt8 = try reader.read()
                guard let action = KeyAction(rawValue: rawAction) else { throw InputCodecError.malformed("key action \(rawAction)") }
                return (seq, .key(KeyCode(rawValue: code), action))
            case .text:
                let length = Int(try reader.read(UInt16.self))
                guard length <= maxTextBytes else { throw InputCodecError.malformed("text of \(length) bytes") }
                let bytes = try reader.readBytes(length)
                guard let text = String(validatingUTF8Bytes: bytes) else { throw InputCodecError.malformed("text is not UTF-8") }
                return (seq, .text(text))
            case .releaseAll:
                return (seq, .releaseAll)
            case .cursor:
                return nil
            }
        } catch let error as InputCodecError {
            throw error
        } catch {
            throw .truncated
        }
    }

    /// - Returns: `nil` for a type this build doesn't know, including client → agent types.
    public static func decodeReport(_ frame: Frame) throws(InputCodecError) -> CursorReport? {
        guard frame.kind == .input else { throw .notInputFrame(rawKind: frame.rawKind) }
        var reader = ByteReader(frame.payload)
        do {
            let rawType: UInt8 = try reader.read()
            let ackSeq: UInt32 = try reader.read()
            guard rawType == EventType.cursor.rawValue else { return nil }
            let displayID: UInt32 = try reader.read()
            let x: UInt16 = try reader.read()
            let y: UInt16 = try reader.read()
            let flags: UInt8 = try reader.read()
            return CursorReport(
                ackSeq: ackSeq, displayID: displayID, x: x, y: y, visible: flags & 1 != 0, onStreamedDisplay: flags & 2 != 0)
        } catch {
            throw .truncated
        }
    }

    private static func bits(_ value: Float) -> UInt32 {
        (value.isFinite ? value : 0).bitPattern
    }

    private static func float(_ reader: inout ByteReader) throws -> Float {
        let value = Float(bitPattern: try reader.read(UInt32.self))
        guard value.isFinite else { throw InputCodecError.malformed("non-finite float") }
        return value
    }

    /// The longest prefix of whole characters that fits in `maxTextBytes`.
    static func clipped(_ text: String) -> Substring {
        guard text.utf8.count > maxTextBytes else { return text[...] }
        var end = text.startIndex
        var count = 0
        for index in text.indices {
            let next = text.index(after: index)
            let size = text[index..<next].utf8.count
            if count + size > maxTextBytes { break }
            count += size
            end = next
        }
        return text[..<end]
    }
}

extension String {
    fileprivate init?(validatingUTF8Bytes bytes: [UInt8]) {
        guard let string = String(validating: bytes, as: UTF8.self) else { return nil }
        self = string
    }
}
