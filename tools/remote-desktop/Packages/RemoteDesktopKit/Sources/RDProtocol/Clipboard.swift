import CryptoKit
import Foundation

// The clipboard's value types (docs/M7-DESIGN.md §3.2). None of them can print its bytes: whatever
// asks (`description`, `debugDescription`, `Mirror`, `dump`), the answer is types and sizes.

/// What a clipboard representation is. Stored as its wire byte so a type added later still decodes.
public struct ClipboardType: RawRepresentable, Sendable, Hashable, Codable {
    public var rawValue: UInt8
    public init(rawValue: UInt8) { self.rawValue = rawValue }

    /// UTF-8, no NUL.
    public static let text = ClipboardType(rawValue: 1)
    public static let rtf = ClipboardType(rawValue: 2)
    public static let png = ClipboardType(rawValue: 3)
    public static let jpeg = ClipboardType(rawValue: 4)
    // 5 is reserved for HTML.

    public var isImage: Bool { self == .png || self == .jpeg }
    /// False for a type this build only skips.
    public var isKnown: Bool { (1...4).contains(rawValue) }

    public var name: String {
        switch self {
        case .text: "text"
        case .rtf: "rtf"
        case .png: "png"
        case .jpeg: "jpeg"
        default: "type\(rawValue)"
        }
    }

    public init(from decoder: any Decoder) throws {
        rawValue = try decoder.singleValueContainer().decode(UInt8.self)
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(rawValue)
    }
}

/// SHA-256 of a clipboard's representations. Prints as its first four bytes.
public struct ClipboardDigest: Sendable, Hashable, CustomStringConvertible, CustomDebugStringConvertible {
    public let bytes: [UInt8]

    public init(bytes: [UInt8]) { self.bytes = bytes }

    public var description: String { bytes.prefix(4).map { String(format: "%02x", $0) }.joined() }
    public var debugDescription: String { description }
}

/// Types and byte counts of a clipboard: everything a log or a status line may say about one.
public struct ClipboardSummary: Sendable, Equatable, Codable, CustomStringConvertible {
    public var types: [UInt8]
    public var bytes: [Int]

    public init(types: [UInt8], bytes: [Int]) {
        self.types = types
        self.bytes = bytes
    }

    public var totalBytes: Int { bytes.reduce(0, +) }

    /// `"text 1.2 KB + png 340 KB"`.
    public var description: String {
        guard !types.isEmpty else { return "empty" }
        return zip(types, bytes).map { "\(ClipboardType(rawValue: $0).name) \(Self.size($1))" }.joined(separator: " + ")
    }

    static func size(_ bytes: Int) -> String {
        switch bytes {
        case ..<1024: "\(bytes) B"
        case ..<(1024 * 1024): Self.rounded(Double(bytes) / 1024) + " KB"
        default: Self.rounded(Double(bytes) / (1024 * 1024)) + " MB"
        }
    }

    private static func rounded(_ value: Double) -> String {
        value < 10 ? String(format: "%.1f", value) : String(format: "%.0f", value)
    }
}

/// One copy: the same thing in up to three forms (text, RTF, one image).
public struct ClipboardContent: Sendable, Equatable {
    public struct Representation: Sendable, Equatable {
        public var type: ClipboardType
        public var data: Data

        public init(type: ClipboardType, data: Data) {
            self.type = type
            self.data = data
        }
    }

    /// In wire order: text, RTF, image. At most one of each, and at most one image.
    public private(set) var representations: [Representation]

    /// Empty strings and empty data count as absent. An `image` whose type is not an image type is ignored.
    public init(text: String? = nil, rtf: Data? = nil, image: Representation? = nil) {
        var all: [Representation] = []
        if let text, !text.isEmpty { all.append(Representation(type: .text, data: Data(text.utf8))) }
        if let rtf, !rtf.isEmpty { all.append(Representation(type: .rtf, data: rtf)) }
        if let image, image.type.isImage, !image.data.isEmpty { all.append(image) }
        representations = all
    }

    /// For the decoder and `ClipboardLimits.fit`: `representations` are already valid and in order.
    init(validated representations: [Representation]) {
        self.representations = representations
    }

    public var isEmpty: Bool { representations.isEmpty }

    public var text: String? {
        representations.first { $0.type == .text }.flatMap { String(data: $0.data, encoding: .utf8) }
    }

    public var rtf: Data? { representations.first { $0.type == .rtf }?.data }

    public var image: Representation? { representations.first { $0.type.isImage } }

    public var summary: ClipboardSummary {
        ClipboardSummary(types: representations.map(\.type.rawValue), bytes: representations.map(\.data.count))
    }

    /// SHA-256 over every representation's type, length and bytes, in order.
    public var digest: ClipboardDigest {
        var hash = SHA256()
        for representation in representations {
            var head = ByteWriter(capacity: 5)
            head.write(representation.type.rawValue)
            head.write(UInt32(truncatingIfNeeded: representation.data.count))
            hash.update(data: head.bytes)
            hash.update(data: representation.data)
        }
        return ClipboardDigest(bytes: Array(hash.finalize()))
    }
}

/// How much of a clipboard may travel. Enforced by the sender (`fit`) and again by the receiver (`ClipboardCodec.decode`).
public struct ClipboardLimits: Sendable, Equatable, Codable {
    public var maxTextBytes: Int
    public var maxRTFBytes: Int
    public var maxImageBytes: Int

    public init(maxTextBytes: Int = 1 << 20, maxRTFBytes: Int = 2 << 20, maxImageBytes: Int = 8 << 20) {
        self.maxTextBytes = maxTextBytes
        self.maxRTFBytes = maxRTFBytes
        self.maxImageBytes = maxImageBytes
    }

    /// Plain text only: for Low Data Mode.
    public static let textOnly = ClipboardLimits(maxRTFBytes: 0, maxImageBytes: 0)

    /// The most a transfer within these limits can occupy on the wire.
    public var maxTransferBytes: Int {
        ClipboardCodec.headSize + ClipboardCodec.maxRepresentations * ClipboardCodec.representationHeadSize
            + max(maxTextBytes, 0) + max(maxRTFBytes, 0) + max(maxImageBytes, 0)
    }

    public func limit(for type: ClipboardType) -> Int {
        switch type {
        case .text: maxTextBytes
        case .rtf: maxRTFBytes
        default: type.isImage ? maxImageBytes : 0
        }
    }

    /// The smaller of each cap.
    public func intersection(_ other: ClipboardLimits) -> ClipboardLimits {
        ClipboardLimits(
            maxTextBytes: min(maxTextBytes, other.maxTextBytes), maxRTFBytes: min(maxRTFBytes, other.maxRTFBytes),
            maxImageBytes: min(maxImageBytes, other.maxImageBytes))
    }

    /// What may be sent of `content`: every representation over its cap is left out. `content` is
    /// `nil` if nothing is left; `dropped` says what went, for the UI.
    public func fit(_ content: ClipboardContent) -> (content: ClipboardContent?, dropped: [ClipboardType]) {
        var kept: [ClipboardContent.Representation] = []
        var dropped: [ClipboardType] = []
        for representation in content.representations {
            if representation.data.count <= limit(for: representation.type) {
                kept.append(representation)
            } else {
                dropped.append(representation.type)
            }
        }
        return (kept.isEmpty ? nil : ClipboardContent(validated: kept), dropped)
    }
}

/// One clipboard on its way to the peer: the body of a clipboard stream.
public struct ClipboardTransfer: Sendable, Equatable {
    public enum Reason: UInt8, Sendable {
        /// The sender's clipboard changed.
        case copy = 0
        /// The answer to `clipboardRequest`, or the user's own Paste tap.
        case requested = 1
    }

    /// The sender's counter for this session, from 1.
    public var sequence: UInt32
    public var reason: Reason
    public var content: ClipboardContent

    public init(sequence: UInt32, reason: Reason = .copy, content: ClipboardContent) {
        self.sequence = sequence
        self.reason = reason
        self.content = content
    }
}

// MARK: - Redaction

extension ClipboardContent.Representation: CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
    public var description: String { "\(type.name) \(ClipboardSummary.size(data.count))" }
    public var debugDescription: String { description }
    public var customMirror: Mirror { Mirror(self, children: ["summary": description]) }
}

extension ClipboardContent: CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
    public var description: String { summary.description }
    public var debugDescription: String { description }
    public var customMirror: Mirror { Mirror(self, children: ["summary": description]) }
}

extension ClipboardTransfer: CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
    public var description: String { "seq \(sequence) \(reason == .requested ? "requested" : "copy"): \(content.summary)" }
    public var debugDescription: String { description }
    public var customMirror: Mirror { Mirror(self, children: ["summary": description]) }
}
