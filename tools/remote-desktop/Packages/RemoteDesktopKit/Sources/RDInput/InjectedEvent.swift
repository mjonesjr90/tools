import CoreGraphics
import RDProtocol

public enum MouseEventKind: Sendable, Equatable {
    /// The pointer moved with no button held.
    case moved
    /// The pointer moved with `button` held.
    case dragged
    case down
    case up
}

/// Exactly what one posted `CGEvent` needs. The injector produces these; a sink posts them.
public enum InjectedEvent: Sendable, Equatable {
    /// `at` is in global display points. `clickCount` is 0 for a plain move. `deltaX`/`deltaY` are
    /// the whole points moved since the previous mouse event.
    case mouse(MouseEventKind, at: CGPoint, button: MouseButton, clickCount: Int, deltaX: Int, deltaY: Int, flags: ModifierFlags)
    /// A modifier key code is posted as a flags-changed event; `flags` is the state after it.
    case key(KeyCode, down: Bool, isRepeat: Bool, flags: ModifierFlags)
    case scroll(dx: Double, dy: Double, phase: ScrollPhase, momentum: MomentumPhase, lineUnits: Bool, flags: ModifierFlags)
    case text(String)
}
