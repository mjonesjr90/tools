import CoreGraphics
import RDProtocol

/// Where injected events go: `CGEventSink` in the Mac app, `RecordingInputSink` in tests.
/// Every member is called from the input stream's task and must not block.
public protocol InputSink: Sendable {
    /// Posts one event. Synchronous; returns once the event is queued with the system.
    func post(_ event: InjectedEvent)
    /// The pointer's real position in global display points (origin top-left of the main display),
    /// or `nil` if it can't be read.
    func cursorLocation() -> CGPoint?
    func displayLayout() -> DisplayLayout
    /// Whether posting works right now, and why not. The session polls this and tells the viewer
    /// when it changes; while `enabled` is false nothing is posted.
    var status: InputStatus { get }
}
