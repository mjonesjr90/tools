import Foundation

/// A message on the pairing stream (`StreamKind.pairing`). Encoded like a control message: JSON
/// `{"type":…,"body":…}` inside a `Frame` of kind `.control`, at most `PairingCodec.maxPayloadSize` bytes.
///
/// The exchange is one request and one answer; then the connection ends (docs/M3-DESIGN.md §3.2).
public enum PairingMessage: Sendable, Equatable {
    /// Client → agent.
    case pairRequest(PairRequest)
    /// Agent → client.
    case pairResult(PairResult)
    /// A type this build doesn't know. Never sent.
    case unknown(type: String)
}

public struct PairRequest: Sendable, Equatable, Codable {
    /// The one-time token from the pairing code, base64url without padding. The client only
    /// sends it after pinning the agent's certificate, so nobody else can read it.
    public var token: String
    public var deviceName: String
    public var deviceModel: String
    public var appVersion: String

    public init(token: String, deviceName: String, deviceModel: String, appVersion: String) {
        self.token = token
        self.deviceName = deviceName
        self.deviceModel = deviceModel
        self.appVersion = appVersion
    }
}

public struct PairResult: Sendable, Equatable, Codable {
    /// Why the agent said no. Sent as a string; one this build doesn't know decodes as `.denied`.
    public enum Failure: String, Sendable, Equatable, Codable {
        case badToken
        case expired
        case tooManyAttempts
        /// No pairing window is open on the Mac.
        case notPairing
        /// The Mac's list of paired devices is full.
        case full
        case denied

        public init(from decoder: any Decoder) throws {
            self = Failure(rawValue: try decoder.singleValueContainer().decode(String.self)) ?? .denied
        }
    }

    public var ok: Bool
    public var failure: Failure?
    /// A UUID the agent keeps. Lets the client replace an old entry for the same Mac.
    public var agentID: String?
    public var agentName: String?
    /// Tailscale addresses the agent listens on, IPv4 first.
    public var addresses: [String]?
    /// The agent's MagicDNS name.
    public var hostName: String?

    public init(
        ok: Bool, failure: Failure? = nil, agentID: String? = nil, agentName: String? = nil, addresses: [String]? = nil,
        hostName: String? = nil
    ) {
        self.ok = ok
        self.failure = failure
        self.agentID = agentID
        self.agentName = agentName
        self.addresses = addresses
        self.hostName = hostName
    }

    public static func refused(_ failure: Failure) -> PairResult {
        PairResult(ok: false, failure: failure)
    }
}

public enum PairingCodec {
    /// The largest pairing message either side accepts. Use it as `FrameDecoder(maxPayloadSize:)`.
    public static let maxPayloadSize = 1024

    public static func encode(_ message: PairingMessage) throws(ControlCodecError) -> Frame {
        if case .unknown = message { throw .cannotEncodeUnknown }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        do {
            return Frame(kind: .control, payload: Array(try encoder.encode(PairingEnvelope(message))))
        } catch {
            throw .malformed(String(describing: error))
        }
    }

    public static func decode(_ frame: Frame) throws(ControlCodecError) -> PairingMessage {
        guard frame.kind == .control else { throw .notControlFrame(rawKind: frame.rawKind) }
        guard frame.payload.count <= maxPayloadSize else { throw .malformed("pairing message too large") }
        do {
            return try JSONDecoder().decode(PairingEnvelope.self, from: Data(frame.payload)).message
        } catch {
            throw .malformed(String(describing: error))
        }
    }
}

private struct PairingEnvelope: Codable {
    let message: PairingMessage

    init(_ message: PairingMessage) { self.message = message }

    private enum CodingKeys: String, CodingKey { case type, body }

    init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let type = try container.decode(String.self, forKey: .type)
        switch type {
        case "pairRequest": message = .pairRequest(try container.decode(PairRequest.self, forKey: .body))
        case "pairResult": message = .pairResult(try container.decode(PairResult.self, forKey: .body))
        default: message = .unknown(type: type)
        }
    }

    func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        switch message {
        case .pairRequest(let body):
            try container.encode("pairRequest", forKey: .type)
            try container.encode(body, forKey: .body)
        case .pairResult(let body):
            try container.encode("pairResult", forKey: .type)
            try container.encode(body, forKey: .body)
        case .unknown(let type):
            throw EncodingError.invalidValue(
                type, .init(codingPath: [], debugDescription: "unknown pairing messages are decode-only"))
        }
    }
}
