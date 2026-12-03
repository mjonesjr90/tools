import Foundation

/// The one-time secret in a pairing code: 16 bytes from the system's random generator.
///
/// It is held in memory only and never logged: its description is redacted, and `==` takes the
/// same time whether or not the tokens match.
public struct PairingToken: Sendable, Equatable, CustomStringConvertible, CustomDebugStringConvertible {
    public static let byteCount = 16

    private let bytes: [UInt8]

    public init?(bytes: [UInt8]) {
        guard bytes.count == Self.byteCount else { return nil }
        self.bytes = bytes
    }

    /// Parses unpadded base64url (22 characters).
    public init?(base64URL: String) {
        guard let bytes = Base64URL.decode(base64URL) else { return nil }
        self.init(bytes: bytes)
    }

    public static func random() -> PairingToken {
        var generator = SystemRandomNumberGenerator()
        return PairingToken(bytes: (0..<byteCount).map { _ in UInt8.random(in: .min ... .max, using: &generator) })!
    }

    /// Unpadded base64url, as it travels in the pairing code and in `pairRequest`.
    public var base64URL: String { Base64URL.encode(bytes) }

    public static func == (lhs: PairingToken, rhs: PairingToken) -> Bool {
        var difference: UInt8 = 0
        for index in 0..<byteCount { difference |= lhs.bytes[index] ^ rhs.bytes[index] }
        return difference == 0
    }

    public var description: String { "PairingToken(redacted)" }
    public var debugDescription: String { description }
}

public enum PairingPayloadError: Error, Equatable {
    /// The text does not start with `rdpair:`. Some other QR code.
    case notAPairingCode
    /// A pairing code of a version this build does not read.
    case unsupportedVersion
    case invalid(PairingPayload.Field)
}

/// What the Mac shows as a QR code and the phone scans (docs/M3-DESIGN.md §3.1):
///
///     rdpair:1?a=100.101.102.103&h=macbook.example.ts.net&p=7300&t=<22 chars>&f=<43 chars>&n=MacBook%20Pro
///
/// It carries a secret (the token), so treat `text` like a password: show it, never log it.
public struct PairingPayload: Sendable, Equatable {
    public enum Field: String, Sendable, Equatable {
        case address, hostName, port, token, fingerprint, agentName
        /// The whole text is longer than `maxLength`.
        case length
    }

    public static let scheme = "rdpair"
    public static let version = "1"
    /// The longest text a decoder accepts, in UTF-8 bytes.
    public static let maxLength = 512
    public static let maxAgentNameLength = 64

    /// The Tailscale IPv4 address the agent is listening on.
    public var address: String
    /// The agent's MagicDNS name: a fallback if the address changes.
    public var hostName: String?
    public var port: UInt16
    public var token: PairingToken
    /// SHA-256 of the agent's certificate. The client pins this before it sends the token.
    public var fingerprint: CertificateFingerprint
    /// For the UI only.
    public var agentName: String?

    public init(
        address: String, hostName: String? = nil, port: UInt16 = 7300, token: PairingToken,
        fingerprint: CertificateFingerprint, agentName: String? = nil
    ) {
        self.address = address
        self.hostName = hostName
        self.port = port
        self.token = token
        self.fingerprint = fingerprint
        self.agentName = agentName
    }

    /// The pairing code as text. A missing host name or agent name is left out. The agent name is
    /// cut to `maxAgentNameLength` characters, and further if the text would pass `maxLength`
    /// (a name in a script that percent-encodes to many bytes), so the result always parses.
    public var text: String {
        var parts = ["a=" + Self.escape(address)]
        if let hostName, !hostName.isEmpty { parts.append("h=" + Self.escape(hostName)) }
        parts.append("p=\(port)")
        parts.append("t=" + token.base64URL)
        parts.append("f=" + fingerprint.base64URL)
        let head = "\(Self.scheme):\(Self.version)?" + parts.joined(separator: "&")
        var name = String((agentName ?? "").prefix(Self.maxAgentNameLength))
        while !name.isEmpty {
            let candidate = head + "&n=" + Self.escape(name)
            if candidate.utf8.count <= Self.maxLength { return candidate }
            name.removeLast()
        }
        return head
    }

    /// Parses a scanned or pasted pairing code. Surrounding whitespace is ignored, unknown keys
    /// are skipped, and a known key that appears twice is an error.
    public init(parsing text: String) throws(PairingPayloadError) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.hasPrefix(Self.scheme + ":") else { throw .notAPairingCode }
        guard trimmed.utf8.count <= Self.maxLength else { throw .invalid(.length) }
        let rest = trimmed.dropFirst(Self.scheme.count + 1)
        let pieces = rest.split(separator: "?", maxSplits: 1, omittingEmptySubsequences: false)
        guard pieces[0] == Self.version else { throw .unsupportedVersion }

        var values: [Field: String] = [:]
        let query = pieces.count > 1 ? pieces[1] : ""
        for pair in query.split(separator: "&") {
            let keyValue = pair.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
            let field: Field
            switch keyValue[0] {
            case "a": field = .address
            case "h": field = .hostName
            case "p": field = .port
            case "t": field = .token
            case "f": field = .fingerprint
            case "n": field = .agentName
            default: continue
            }
            guard keyValue.count == 2, values[field] == nil, let value = Self.unescape(keyValue[1]) else {
                throw .invalid(field)
            }
            values[field] = value
        }

        guard let address = values[.address], Self.isTailscaleIPv4(address) else { throw .invalid(.address) }
        self.address = address

        if let hostName = values[.hostName] {
            guard Self.isHostName(hostName) else { throw .invalid(.hostName) }
            self.hostName = hostName
        } else {
            hostName = nil
        }

        if let portText = values[.port] {
            guard portText.utf8.allSatisfy({ (UInt8(ascii: "0")...UInt8(ascii: "9")).contains($0) }),
                let port = UInt16(portText), port != 0
            else { throw .invalid(.port) }
            self.port = port
        } else {
            port = 7300
        }

        guard let token = values[.token].flatMap(PairingToken.init(base64URL:)) else { throw .invalid(.token) }
        self.token = token
        guard let fingerprint = values[.fingerprint].flatMap(CertificateFingerprint.init(base64URL:)) else {
            throw .invalid(.fingerprint)
        }
        self.fingerprint = fingerprint

        if let name = values[.agentName] {
            guard !name.isEmpty, name.count <= Self.maxAgentNameLength,
                name.unicodeScalars.allSatisfy({ !CharacterSet.controlCharacters.contains($0) })
            else { throw .invalid(.agentName) }
            agentName = name
        } else {
            agentName = nil
        }
    }

    // MARK: Field rules

    /// A dotted quad in `100.64.0.0/10`, written canonically (no leading zeros, nothing else).
    static func isTailscaleIPv4(_ text: String) -> Bool {
        let parts = text.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 4 else { return false }
        var octets: [UInt8] = []
        for part in parts {
            guard (1...3).contains(part.utf8.count),
                part.utf8.allSatisfy({ (UInt8(ascii: "0")...UInt8(ascii: "9")).contains($0) }),
                let value = UInt8(part), String(value) == part
            else { return false }
            octets.append(value)
        }
        return octets[0] == 100 && (octets[1] & 0xC0) == 64
    }

    static func isHostName(_ text: String) -> Bool {
        guard (1...253).contains(text.utf8.count) else { return false }
        let labels = text.split(separator: ".", omittingEmptySubsequences: false)
        return labels.allSatisfy { label in
            (1...63).contains(label.utf8.count) && label.first != "-" && label.last != "-"
                && label.utf8.allSatisfy { byte in
                    (UInt8(ascii: "a")...UInt8(ascii: "z")).contains(byte)
                        || (UInt8(ascii: "A")...UInt8(ascii: "Z")).contains(byte)
                        || (UInt8(ascii: "0")...UInt8(ascii: "9")).contains(byte) || byte == UInt8(ascii: "-")
                }
        }
    }

    // MARK: Percent-encoding

    private static func isUnreserved(_ byte: UInt8) -> Bool {
        (UInt8(ascii: "a")...UInt8(ascii: "z")).contains(byte) || (UInt8(ascii: "A")...UInt8(ascii: "Z")).contains(byte)
            || (UInt8(ascii: "0")...UInt8(ascii: "9")).contains(byte) || byte == UInt8(ascii: "-")
            || byte == UInt8(ascii: ".") || byte == UInt8(ascii: "_") || byte == UInt8(ascii: "~")
    }

    private static func escape(_ text: String) -> String {
        var result = ""
        for byte in text.utf8 {
            if isUnreserved(byte) {
                result.unicodeScalars.append(Unicode.Scalar(byte))
            } else {
                let digits = String(byte, radix: 16, uppercase: true)
                result += "%" + (digits.count == 1 ? "0" + digits : digits)
            }
        }
        return result
    }

    /// `nil` for a broken escape, a character that should have been escaped, or bytes that are not UTF-8.
    private static func unescape(_ text: Substring) -> String? {
        var bytes: [UInt8] = []
        var iterator = text.utf8.makeIterator()
        while let byte = iterator.next() {
            if byte == UInt8(ascii: "%") {
                guard let high = iterator.next().flatMap(hexValue), let low = iterator.next().flatMap(hexValue) else {
                    return nil
                }
                bytes.append(high << 4 | low)
            } else if isUnreserved(byte) {
                bytes.append(byte)
            } else {
                return nil
            }
        }
        return String(validatingUTF8Bytes: bytes)
    }

    private static func hexValue(_ byte: UInt8) -> UInt8? {
        switch byte {
        case UInt8(ascii: "0")...UInt8(ascii: "9"): byte - UInt8(ascii: "0")
        case UInt8(ascii: "a")...UInt8(ascii: "f"): byte - UInt8(ascii: "a") + 10
        case UInt8(ascii: "A")...UInt8(ascii: "F"): byte - UInt8(ascii: "A") + 10
        default: nil
        }
    }
}

extension String {
    /// The string these bytes spell, or `nil` if they are not valid UTF-8.
    fileprivate init?(validatingUTF8Bytes bytes: [UInt8]) {
        guard let text = String(validating: bytes, as: UTF8.self) else { return nil }
        self = text
    }
}
