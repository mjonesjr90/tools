import Foundation

public enum ControlCodecError: Error, Equatable {
    /// The frame is not of kind `.control`.
    case notControlFrame(rawKind: UInt8)
    /// The payload is not a valid control message.
    case malformed(String)
    /// `.unknown` exists only for decoding.
    case cannotEncodeUnknown
}

/// Encodes control messages as JSON: `{"type":"hello","body":{…}}`.
///
/// JSON is used because the control plane carries a handful of messages a second, and it makes
/// adding an optional field or a new message type backward compatible without extra work.
public enum ControlCodec {
    public static func encode(_ message: ControlMessage) throws(ControlCodecError) -> Frame {
        Frame(kind: .control, payload: Array(try encodeJSON(message)))
    }

    public static func decode(_ frame: Frame) throws(ControlCodecError) -> ControlMessage {
        guard frame.kind == .control else {
            throw .notControlFrame(rawKind: frame.rawKind)
        }
        return try decodeJSON(Data(frame.payload))
    }

    public static func encodeJSON(_ message: ControlMessage) throws(ControlCodecError) -> Data {
        if case .unknown = message { throw .cannotEncodeUnknown }
        let encoder = JSONEncoder()
        // Sorted keys make the bytes deterministic, so tests can pin the wire shape.
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        do {
            return try encoder.encode(Envelope(message))
        } catch {
            throw .malformed(String(describing: error))
        }
    }

    public static func decodeJSON(_ data: Data) throws(ControlCodecError) -> ControlMessage {
        do {
            return try JSONDecoder().decode(Envelope.self, from: data).message
        } catch {
            throw .malformed(String(describing: error))
        }
    }
}

private struct Envelope: Codable {
    let message: ControlMessage

    init(_ message: ControlMessage) { self.message = message }

    private enum CodingKeys: String, CodingKey { case type, body }

    init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let type = try container.decode(String.self, forKey: .type)
        func body<T: Decodable>(_: T.Type) throws -> T { try container.decode(T.self, forKey: .body) }
        switch type {
        case "hello": message = .hello(try body(Hello.self))
        case "helloAck": message = .helloAck(try body(HelloAck.self))
        case "reject": message = .reject(try body(Reject.self))
        case "startVideo": message = .startVideo(try body(StartVideo.self))
        case "videoConfig": message = .videoConfig(try body(VideoConfig.self))
        case "requestKeyframe": message = .requestKeyframe(try body(RequestKeyframe.self))
        case "stats": message = .stats(try body(ClientStats.self))
        case "ping": message = .ping(try body(Ping.self))
        case "pong": message = .pong(try body(Pong.self))
        case "bye": message = .bye(try body(Bye.self))
        case "inputStatus": message = .inputStatus(try body(InputStatus.self))
        case "videoFailed": message = .videoFailed(try body(VideoFailed.self))
        case "stopVideo": message = .stopVideo(try body(StopVideo.self))
        case "agentStats": message = .agentStats(try body(AgentStats.self))
        case "clipboardPolicy": message = .clipboardPolicy(try body(ClipboardPolicy.self))
        case "clipboardStatus": message = .clipboardStatus(try body(ClipboardStatus.self))
        case "clipboardRequest": message = .clipboardRequest(try body(ClipboardRequest.self))
        case "clipboardAck": message = .clipboardAck(try body(ClipboardAck.self))
        default: message = .unknown(type: type)
        }
    }

    func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        func put(_ type: String, _ body: some Encodable) throws {
            try container.encode(type, forKey: .type)
            try container.encode(body, forKey: .body)
        }
        switch message {
        case .hello(let body): try put("hello", body)
        case .helloAck(let body): try put("helloAck", body)
        case .reject(let body): try put("reject", body)
        case .startVideo(let body): try put("startVideo", body)
        case .videoConfig(let body): try put("videoConfig", body)
        case .requestKeyframe(let body): try put("requestKeyframe", body)
        case .stats(let body): try put("stats", body)
        case .ping(let body): try put("ping", body)
        case .pong(let body): try put("pong", body)
        case .bye(let body): try put("bye", body)
        case .inputStatus(let body): try put("inputStatus", body)
        case .videoFailed(let body): try put("videoFailed", body)
        case .stopVideo(let body): try put("stopVideo", body)
        case .agentStats(let body): try put("agentStats", body)
        case .clipboardPolicy(let body): try put("clipboardPolicy", body)
        case .clipboardStatus(let body): try put("clipboardStatus", body)
        case .clipboardRequest(let body): try put("clipboardRequest", body)
        case .clipboardAck(let body): try put("clipboardAck", body)
        case .unknown(let type):
            throw EncodingError.invalidValue(
                type, .init(codingPath: [], debugDescription: "unknown control messages are decode-only"))
        }
    }
}
