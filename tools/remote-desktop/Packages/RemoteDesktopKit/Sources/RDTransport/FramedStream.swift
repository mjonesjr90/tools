import Foundation
import RDProtocol

/// Sends and receives `Frame`s on a transport stream.
public struct FramedStream: Sendable {
    public let stream: any TransportStream
    public let maxPayloadSize: Int

    public init(_ stream: any TransportStream, maxPayloadSize: Int = FrameDecoder.defaultMaxPayloadSize) {
        self.stream = stream
        self.maxPayloadSize = maxPayloadSize
    }

    public func send(_ frame: Frame, endOfStream: Bool = false) async throws {
        try await stream.send(Data(frame.encoded()), endOfStream: endOfStream)
    }

    public func send(_ message: ControlMessage) async throws {
        try await send(try ControlCodec.encode(message))
    }

    /// Frames from the peer, in order. **Single consumer; call once.** Finishes when the peer ends
    /// the stream, and throws if the stream fails or a frame exceeds `maxPayloadSize`.
    public func frames() -> AsyncThrowingStream<Frame, any Error> {
        let (frames, continuation) = AsyncThrowingStream<Frame, any Error>.makeStream()
        let stream = stream
        let maxPayloadSize = maxPayloadSize
        let reader = Task {
            var decoder = FrameDecoder(maxPayloadSize: maxPayloadSize)
            do {
                while true {
                    let chunk = try await stream.receive(atMost: 64 * 1024)
                    for frame in try decoder.append(chunk.data) {
                        continuation.yield(frame)
                    }
                    if chunk.endOfStream { break }
                }
                continuation.finish()
            } catch {
                continuation.finish(throwing: error)
            }
        }
        continuation.onTermination = { _ in reader.cancel() }
        return frames
    }

    /// Control messages from the peer. Frames of other kinds, and messages this build can't parse
    /// at the envelope level, end the stream with an error; unknown message types arrive as `.unknown`.
    public func controlMessages() -> AsyncThrowingStream<ControlMessage, any Error> {
        let frames = frames()
        let (messages, continuation) = AsyncThrowingStream<ControlMessage, any Error>.makeStream()
        let reader = Task {
            do {
                for try await frame in frames {
                    // A frame kind we don't know is skipped, per the framing rules.
                    guard frame.kind != nil else { continue }
                    continuation.yield(try ControlCodec.decode(frame))
                }
                continuation.finish()
            } catch {
                continuation.finish(throwing: error)
            }
        }
        continuation.onTermination = { _ in reader.cancel() }
        return messages
    }
}
