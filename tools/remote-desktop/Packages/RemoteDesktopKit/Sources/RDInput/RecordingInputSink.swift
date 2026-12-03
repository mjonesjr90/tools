import CoreGraphics
import RDProtocol
import Synchronization

/// An `InputSink` that posts nothing and remembers everything. Used by the package's tests and by
/// the Mac app's recorded loopback check.
public final class RecordingInputSink: InputSink {
    private struct State {
        var events: [InjectedEvent] = []
        var cursor: CGPoint?
        var layout: DisplayLayout
        var status: InputStatus
        var followsMoves = true
    }

    private let state: Mutex<State>

    public init(
        layout: DisplayLayout = DisplayLayout(displays: [DisplayInfo(id: 1, bounds: CGRect(x: 0, y: 0, width: 1512, height: 982))]),
        cursor: CGPoint? = CGPoint(x: 756, y: 491), status: InputStatus = InputStatus(enabled: true, doubleClickMs: 500)
    ) {
        state = Mutex(State(cursor: cursor, layout: layout, status: status))
    }

    /// Everything posted so far, in order.
    public var events: [InjectedEvent] { state.withLock { $0.events } }

    public func removeAll() { state.withLock { $0.events.removeAll() } }

    /// What `cursorLocation()` returns. Posted mouse events move it, like the real pointer,
    /// unless `followsMoves` is off.
    public var cursor: CGPoint? {
        get { state.withLock { $0.cursor } }
        set { state.withLock { $0.cursor = newValue } }
    }

    public var followsMoves: Bool {
        get { state.withLock { $0.followsMoves } }
        set { state.withLock { $0.followsMoves = newValue } }
    }

    public var layout: DisplayLayout {
        get { state.withLock { $0.layout } }
        set { state.withLock { $0.layout = newValue } }
    }

    public var status: InputStatus {
        get { state.withLock { $0.status } }
        set { state.withLock { $0.status = newValue } }
    }

    public func post(_ event: InjectedEvent) {
        state.withLock { state in
            state.events.append(event)
            if state.followsMoves, case .mouse(_, let point, _, _, _, _, _) = event { state.cursor = point }
        }
    }

    public func cursorLocation() -> CGPoint? { cursor }
    public func displayLayout() -> DisplayLayout { layout }
}
