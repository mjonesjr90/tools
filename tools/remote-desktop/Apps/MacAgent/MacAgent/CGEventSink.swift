import CoreGraphics
import Foundation
import RDInput
import RDProtocol
import Synchronization

/// Posts the injector's events to macOS as `CGEvent`s (M2-DESIGN §3.2). One `InjectedEvent` is one
/// posted event, except text, which is a key down and up per chunk.
///
/// Posting needs the Accessibility permission; without it macOS discards the events silently. The
/// sink does not check: the owner keeps `status` current (permission, "Allow control", secure
/// input, lock), and `AgentSession` reads it, tells the viewer, and stops injecting while
/// `status.enabled` is false.
final class CGEventSink: InputSink {
    /// The choices that are settings rather than code, so a misbehaving combination can be changed
    /// with `defaults write` instead of a rebuild (M2-DESIGN §6).
    struct Options: Sendable, Equatable {
        /// `rd.eventSourceState`: `hid` (default), `combined` or `private`.
        var sourceState: CGEventSourceStateID = .hidSystemState
        /// `rd.eventTap`: `hid` (default), `session` or `annotatedSession`.
        var tap: CGEventTapLocation = .cghidEventTap
        /// `rd.scrollPhases` (default on). Off: plain pixel deltas with no gesture or momentum phase.
        var scrollPhases = true

        static func fromDefaults(_ defaults: UserDefaults = .standard) -> Options {
            var options = Options()
            switch defaults.string(forKey: "rd.eventSourceState")?.lowercased() {
            case "combined", "combinedsessionstate": options.sourceState = .combinedSessionState
            case "private", "privatestate": options.sourceState = .privateState
            default: break
            }
            switch defaults.string(forKey: "rd.eventTap")?.lowercased() {
            case "session", "cgsessioneventtap": options.tap = .cgSessionEventTap
            case "annotatedsession", "cgannotatedsessioneventtap": options.tap = .cgAnnotatedSessionEventTap
            default: break
            }
            if let phases = defaults.object(forKey: "rd.scrollPhases") as? Bool { options.scrollPhases = phases }
            return options
        }
    }

    /// Stamped on every event we post (`CGEventSource.userData`, readable from an event tap as
    /// `.eventSourceUserData`), so a later tap can tell our events from the user's. "RD".
    static let eventTag: Int64 = 0x5244

    /// Text goes out in chunks of at most this many UTF-16 units per key event.
    static let maxUnicodeUnits = 20

    let options: Options

    private let layoutProvider: DisplayLayoutProvider
    private let currentStatus: Mutex<InputStatus>
    /// Everything below is touched only on `queue`.
    private let queue = DispatchQueue(label: "rd.cg-event-sink", qos: .userInteractive)
    nonisolated(unsafe) private let source: CGEventSource?
    nonisolated(unsafe) private var scrollRemainder = CGPoint.zero

    /// - Parameter status: What to report until the owner sets it. Off by default: nothing is
    ///   injected until someone has checked the permission.
    init(
        options: Options = .fromDefaults(), layoutProvider: DisplayLayoutProvider = .shared,
        status: InputStatus = InputStatus(enabled: false, reason: .accessibilityDenied)
    ) {
        self.options = options
        self.layoutProvider = layoutProvider
        currentStatus = Mutex(status)
        let source = CGEventSource(stateID: options.sourceState)
        // By default, posting suppresses the Mac's own keyboard and mouse for 0.25 s after each
        // event, which makes the local trackpad stutter while a viewer is connected.
        source?.localEventsSuppressionInterval = 0
        source?.userData = Self.eventTag
        self.source = source
    }

    // MARK: Status

    /// Whether posting works right now. Settable from any thread; the session polls it.
    var status: InputStatus {
        get { currentStatus.withLock { $0 } }
        set { currentStatus.withLock { $0 = newValue } }
    }

    /// Builds `status` from what the agent knows. "Allow control" off wins over a missing permission
    /// as the reason, because it is the one the user chose.
    func updateStatus(
        accessibilityGranted: Bool, allowControl: Bool, secureInput: Bool, locked: Bool, doubleClickMs: Int?
    ) {
        let reason: InputStatus.Reason? = !allowControl ? .disabled : (!accessibilityGranted ? .accessibilityDenied : nil)
        status = InputStatus(
            enabled: accessibilityGranted && allowControl, reason: reason, secureInput: secureInput, locked: locked,
            doubleClickMs: doubleClickMs)
    }

    // MARK: InputSink

    func cursorLocation() -> CGPoint? {
        CGEvent(source: nil)?.location
    }

    func displayLayout() -> DisplayLayout {
        layoutProvider.layout
    }

    func post(_ event: InjectedEvent) {
        queue.sync {
            switch event {
            case .mouse(let kind, let point, let button, let clickCount, let deltaX, let deltaY, let flags):
                postMouse(kind, at: point, button: button, clickCount: clickCount, deltaX: deltaX, deltaY: deltaY, flags: flags)
            case .key(let code, let down, let isRepeat, let flags):
                postKey(code, down: down, isRepeat: isRepeat, flags: flags)
            case .scroll(let dx, let dy, let phase, let momentum, let lineUnits, let flags):
                postScroll(dx: dx, dy: dy, phase: phase, momentum: momentum, lineUnits: lineUnits, flags: flags)
            case .text(let text):
                postText(text)
            }
        }
    }

    // MARK: Events (on `queue`)

    private func postMouse(
        _ kind: MouseEventKind, at point: CGPoint, button: MouseButton, clickCount: Int, deltaX: Int, deltaY: Int,
        flags: ModifierFlags
    ) {
        let cgButton: CGMouseButton =
            switch button {
            case .left: .left
            case .right: .right
            default: .center
            }
        let type: CGEventType =
            switch (kind, button) {
            case (.moved, _): .mouseMoved
            case (.down, .left): .leftMouseDown
            case (.up, .left): .leftMouseUp
            case (.dragged, .left): .leftMouseDragged
            case (.down, .right): .rightMouseDown
            case (.up, .right): .rightMouseUp
            case (.dragged, .right): .rightMouseDragged
            case (.down, _): .otherMouseDown
            case (.up, _): .otherMouseUp
            case (.dragged, _): .otherMouseDragged
            }
        // Posting a mouse event at a position moves the pointer there; no warp is needed.
        guard
            let event = CGEvent(mouseEventSource: source, mouseType: type, mouseCursorPosition: point, mouseButton: cgButton)
        else { return }
        if kind != .moved {
            event.setIntegerValueField(.mouseEventClickState, value: Int64(clickCount))
            // The initializer only knows left, right and centre; buttons 3 and up need the number.
            event.setIntegerValueField(.mouseEventButtonNumber, value: Int64(button.rawValue))
        }
        if kind == .moved || kind == .dragged {
            event.setIntegerValueField(.mouseEventDeltaX, value: Int64(deltaX))
            event.setIntegerValueField(.mouseEventDeltaY, value: Int64(deltaY))
        }
        event.flags = Self.cgFlags(flags)
        event.post(tap: options.tap)
    }

    private func postKey(_ code: KeyCode, down: Bool, isRepeat: Bool, flags: ModifierFlags) {
        guard let event = CGEvent(keyboardEventSource: source, virtualKey: code.rawValue, keyDown: down) else { return }
        // A real keyboard reports modifier keys (and Caps Lock) as flags-changed, not key down/up.
        if code.isModifier || code == .capsLock, event.type != .flagsChanged {
            event.type = .flagsChanged
        }
        if isRepeat { event.setIntegerValueField(.keyboardEventAutorepeat, value: 1) }
        event.flags = Self.cgFlags(flags)
        event.post(tap: options.tap)
    }

    private func postScroll(
        dx: Double, dy: Double, phase: ScrollPhase, momentum: MomentumPhase, lineUnits: Bool, flags: ModifierFlags
    ) {
        if lineUnits {
            // A mouse wheel: whole lines, no gesture.
            guard dx != 0 || dy != 0,
                let event = CGEvent(
                    scrollWheelEvent2Source: source, units: .line, wheelCount: 2, wheel1: Self.wholeLines(dy),
                    wheel2: Self.wholeLines(dx), wheel3: 0)
            else { return }
            event.flags = Self.cgFlags(flags)
            event.post(tap: options.tap)
            return
        }

        // The wheel fields are whole pixels; what rounding drops is carried into the next event.
        let wantedX = dx + scrollRemainder.x
        let wantedY = dy + scrollRemainder.y
        let pixelsX = wantedX.rounded(.toNearestOrAwayFromZero)
        let pixelsY = wantedY.rounded(.toNearestOrAwayFromZero)
        scrollRemainder = CGPoint(x: wantedX - pixelsX, y: wantedY - pixelsY)
        if phase == .began || phase == .ended || phase == .cancelled || momentum == .end { scrollRemainder = .zero }

        // Without phases only events that actually scroll mean anything.
        guard options.scrollPhases || pixelsX != 0 || pixelsY != 0,
            let event = CGEvent(
                scrollWheelEvent2Source: source, units: .pixel, wheelCount: 2, wheel1: Int32(clamping: Int(pixelsY)),
                wheel2: Int32(clamping: Int(pixelsX)), wheel3: 0)
        else { return }
        event.setIntegerValueField(.scrollWheelEventIsContinuous, value: 1)
        event.setIntegerValueField(.scrollWheelEventPointDeltaAxis1, value: Int64(pixelsY))
        event.setIntegerValueField(.scrollWheelEventPointDeltaAxis2, value: Int64(pixelsX))
        if options.scrollPhases {
            // The wire values are CGScrollPhase / CGMomentumScrollPhase raw values.
            event.setIntegerValueField(.scrollWheelEventScrollPhase, value: Int64(phase.rawValue))
            event.setIntegerValueField(.scrollWheelEventMomentumPhase, value: Int64(momentum.rawValue))
        }
        event.flags = Self.cgFlags(flags)
        event.post(tap: options.tap)
    }

    private func postText(_ text: String) {
        for chunk in Self.chunks(of: text, maxUnits: Self.maxUnicodeUnits) {
            for down in [true, false] {
                guard let event = CGEvent(keyboardEventSource: source, virtualKey: 0, keyDown: down) else { continue }
                chunk.withUnsafeBufferPointer { units in
                    event.keyboardSetUnicodeString(stringLength: units.count, unicodeString: units.baseAddress)
                }
                // Held modifiers must not turn the text into shortcuts.
                event.flags = []
                event.post(tap: options.tap)
            }
        }
    }

    // MARK: Conversions

    static func cgFlags(_ flags: ModifierFlags) -> CGEventFlags {
        var result: CGEventFlags = []
        if flags.contains(.shift) { result.insert(.maskShift) }
        if flags.contains(.control) { result.insert(.maskControl) }
        if flags.contains(.option) { result.insert(.maskAlternate) }
        if flags.contains(.command) { result.insert(.maskCommand) }
        if flags.contains(.capsLock) { result.insert(.maskAlphaShift) }
        if flags.contains(.function) { result.insert(.maskSecondaryFn) }
        if flags.contains(.numericPad) { result.insert(.maskNumericPad) }
        return result
    }

    /// At least one line in the direction asked for, so a small wheel step is not lost.
    private static func wholeLines(_ value: Double) -> Int32 {
        guard value != 0 else { return 0 }
        let rounded = value.rounded(.toNearestOrAwayFromZero)
        return Int32(clamping: Int(rounded == 0 ? (value > 0 ? 1 : -1) : rounded))
    }

    /// Splits text into runs of at most `maxUnits` UTF-16 units without cutting a character
    /// (a surrogate pair, or an emoji sequence that fits) in half.
    static func chunks(of text: String, maxUnits: Int) -> [[UniChar]] {
        var chunks: [[UniChar]] = []
        var current: [UniChar] = []
        for character in text {
            let units = Array(character.utf16)
            if !current.isEmpty, current.count + units.count > maxUnits {
                chunks.append(current)
                current = []
            }
            if units.count > maxUnits {
                // One grapheme longer than a whole event: split it between scalars instead.
                for scalar in character.unicodeScalars {
                    let scalarUnits = Array(String(scalar).utf16)
                    if !current.isEmpty, current.count + scalarUnits.count > maxUnits {
                        chunks.append(current)
                        current = []
                    }
                    current += scalarUnits
                }
            } else {
                current += units
            }
        }
        if !current.isEmpty { chunks.append(current) }
        return chunks
    }
}
