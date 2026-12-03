import Foundation

/// The video codecs the wire format can carry. The raw value is the name used in `VideoConfig.codec`.
public enum VideoCodec: String, Sendable, CaseIterable {
    case h264
    /// HEVC Main, 8-bit 4:2:0 (M4).
    case hevc
}

/// One encoded video frame, as it travels from the agent's encoder to the client's decoder.
public struct EncodedFrame: Sendable, Equatable {
    /// Which video stream this belongs to. Stamped by `AgentSession` from the `VideoConfig`.
    public var streamID: UInt8
    /// The `VideoConfig.epoch` this frame was encoded under. Stamped by `AgentSession`.
    public var epoch: UInt8
    /// Increments by one per frame sent on a stream, starting at 0, wrapping at `UInt32.max`.
    /// Stamped by `AgentSession` when the frame is sent, so sources leave it at 0.
    public var frameID: UInt32
    /// When the frame was captured, on the agent's host clock.
    public var captureTimestamp: MediaTimestamp
    /// True for an IDR frame, which decodes without any earlier frame.
    public var isKeyframe: Bool
    /// The codec's parameter sets, present on keyframes. H.264: `[SPS, PPS]`; HEVC: `[VPS, SPS, PPS]`. Each is a bare NAL
    /// unit with no start code or length prefix.
    public var parameterSets: [Data]
    /// The frame in AVCC form: each NAL unit preceded by its length as 4 big-endian bytes.
    public var payload: Data
    /// What `payload` and `parameterSets` are encoded with. Travels in the frame header, so a
    /// frame can be decoded before the `VideoConfig` of its epoch has arrived.
    public var codec: VideoCodec

    public init(
        streamID: UInt8 = 1, epoch: UInt8 = 0, frameID: UInt32 = 0, captureTimestamp: MediaTimestamp,
        isKeyframe: Bool, parameterSets: [Data] = [], payload: Data, codec: VideoCodec = .h264
    ) {
        self.codec = codec
        self.streamID = streamID
        self.epoch = epoch
        self.frameID = frameID
        self.captureTimestamp = captureTimestamp
        self.isKeyframe = isKeyframe
        self.parameterSets = parameterSets
        self.payload = payload
    }
}
