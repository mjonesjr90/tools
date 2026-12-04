/// The first byte of every transport stream, telling the receiver what the stream carries.
/// Raw values are on the wire, so never reuse or renumber one.
///
/// A receiver that reads a value it doesn't know drains and ignores that stream; it does not
/// close the connection. That lets a newer peer add stream kinds without breaking an older one.
public enum StreamKind: UInt8, Sendable, CaseIterable {
    /// Bidirectional, opened by the client. Carries `Frame`s of JSON control messages.
    case control = 0x01
    /// Unidirectional, opened by the agent. One encoded video frame, ended by FIN.
    case video = 0x02
    /// Bidirectional, opened by the client (M2).
    case input = 0x03
    /// Unidirectional, opened by whichever side has a new clipboard (M7). One `ClipboardTransfer`
    /// (`ClipboardCodec`), ended by FIN. Only when both sides list the `"clipboard"` feature.
    case clipboard = 0x04
    /// Either side (M9).
    case file = 0x05
    /// Bidirectional, opened by the client (M3). The only stream an unpaired device may use:
    /// one `pairRequest`, answered by one `pairResult` (see `PairingMessage`).
    case pairing = 0x06
}
