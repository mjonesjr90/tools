import CoreGraphics
import Foundation
import RDProtocol

/// What the injector needs to know about the Mac at the moment an event arrives.
public struct InjectionContext: Sendable, Equatable {
    public var layout: DisplayLayout
    /// The display being streamed. Absolute positions are on it, and the pointer is kept on it.
    /// `nil` before video starts: absolute moves are dropped and relative ones may go anywhere.
    public var streamedDisplay: UInt32?
    /// The current `VideoConfig.epoch`. An absolute move from another epoch is dropped.
    public var epoch: UInt8?
    /// The pointer's real position, if the caller read it (see `InputInjector.wantsCursor`).
    public var cursor: CGPoint?
    /// A monotonic clock, in seconds.
    public var time: TimeInterval

    public init(layout: DisplayLayout, streamedDisplay: UInt32?, epoch: UInt8?, cursor: CGPoint?, time: TimeInterval) {
        self.layout = layout
        self.streamedDisplay = streamedDisplay
        self.epoch = epoch
        self.cursor = cursor
        self.time = time
    }
}

/// Turns wire events into the events to post. Pure: no clock, no CoreGraphics calls.
///
/// It owns the three pieces of state the wire leaves to the agent: where the pointer is (so
/// relative moves integrate without losing deltas), which buttons are held (a move becomes a
/// drag), and which keys are held (the modifier flags on every event, and what to release when
/// the viewer goes away).
public struct InputInjector: Sendable {
    /// After this long without injecting a move, the pointer position is taken from the Mac again
    /// (someone may have moved the real mouse). Sooner than that the Mac's own value can lag
    /// behind what was just posted.
    public static let cursorResyncInterval: TimeInterval = 0.1

    /// Where the injector believes the pointer is.
    public private(set) var cursor: CGPoint?
    private var lastMoveTime: TimeInterval?
    private var remainder: CGPoint = .zero
    /// Held buttons, oldest first, with the click count of their press.
    private var buttons: [(button: MouseButton, clickCount: Int)] = []
    /// Held keys, oldest first.
    private var keys: [KeyCode] = []
    private var capsLockOn = false

    public init() {}

    public var hasHeldInput: Bool { !buttons.isEmpty || !keys.isEmpty }
    public var heldKeys: [KeyCode] { keys }
    public var heldButtons: [MouseButton] { buttons.map(\.button) }

    /// The modifier state from the held keys.
    public var flags: ModifierFlags {
        var flags: ModifierFlags = capsLockOn ? .capsLock : []
        for key in keys {
            if let flag = ModifierFlags.modifier(for: key) { flags.insert(flag) }
        }
        return flags
    }

    /// True if the next `handle` should be given the real pointer position in its context.
    public func wantsCursor(at time: TimeInterval) -> Bool {
        guard cursor != nil, let lastMoveTime else { return true }
        return time - lastMoveTime >= Self.cursorResyncInterval || time < lastMoveTime
    }

    public mutating func handle(_ event: InputEvent, context: InjectionContext) -> [InjectedEvent] {
        switch event {
        case .moveRelative(let dx, let dy):
            let base = position(context)
            let target = context.layout.clamp(
                CGPoint(x: base.x + CGFloat(dx), y: base.y + CGFloat(dy)), to: context.streamedDisplay)
            return [move(to: target, rawDelta: CGPoint(x: CGFloat(dx), y: CGFloat(dy)), context: context)]

        case .moveAbsolute(let epoch, let x, let y):
            if let current = context.epoch, current != epoch { return [] }
            guard let display = context.streamedDisplay,
                let target = context.layout.point(normalizedX: x, y: y, on: display)
            else { return [] }
            let base = position(context)
            return [move(to: target, rawDelta: CGPoint(x: target.x - base.x, y: target.y - base.y), context: context)]

        case .button(let button, let down, let clickCount):
            let point = position(context)
            cursor = point
            if down {
                guard !buttons.contains(where: { $0.button == button }) else { return [] }
                let count = max(Int(clickCount), 1)
                buttons.append((button, count))
                return [.mouse(.down, at: point, button: button, clickCount: count, deltaX: 0, deltaY: 0, flags: flags)]
            }
            guard let index = buttons.firstIndex(where: { $0.button == button }) else { return [] }
            buttons.remove(at: index)
            return [
                .mouse(.up, at: point, button: button, clickCount: max(Int(clickCount), 1), deltaX: 0, deltaY: 0, flags: flags)
            ]

        case .scroll(let dx, let dy, let phase, let momentum, let lineUnits):
            return [
                .scroll(dx: Double(dx), dy: Double(dy), phase: phase, momentum: momentum, lineUnits: lineUnits, flags: flags)
            ]

        case .key(let code, let action):
            let held = keys.contains(code)
            switch action {
            case .down:
                if held { return [.key(code, down: true, isRepeat: true, flags: keyFlags(code))] }
                keys.append(code)
                if code == .capsLock { capsLockOn.toggle() }
                return [.key(code, down: true, isRepeat: false, flags: keyFlags(code))]
            case .repeat:
                // A repeat for a key that was released behind the viewer's back (the watchdog) is dropped.
                guard held else { return [] }
                return [.key(code, down: true, isRepeat: true, flags: keyFlags(code))]
            case .up:
                guard let index = keys.firstIndex(of: code) else { return [] }
                keys.remove(at: index)
                return [.key(code, down: false, isRepeat: false, flags: keyFlags(code))]
            }

        case .text(let text):
            return text.isEmpty ? [] : [.text(text)]

        case .releaseAll:
            return releaseAll()
        }
    }

    /// Releases everything held: ordinary keys, then buttons, then modifiers, so a Cmd-drag ends
    /// with Cmd still down at the mouse-up. Safe to call when nothing is held.
    public mutating func releaseAll() -> [InjectedEvent] {
        var events: [InjectedEvent] = []
        for key in keys where !key.isModifier {
            keys.removeAll { $0 == key }
            events.append(.key(key, down: false, isRepeat: false, flags: keyFlags(key)))
        }
        let point = cursor ?? .zero
        while let held = buttons.popLast() {
            events.append(
                .mouse(.up, at: point, button: held.button, clickCount: held.clickCount, deltaX: 0, deltaY: 0, flags: flags))
        }
        while let key = keys.popLast() {
            events.append(.key(key, down: false, isRepeat: false, flags: keyFlags(key)))
        }
        return events
    }

    // MARK: Pieces

    private func keyFlags(_ code: KeyCode) -> ModifierFlags {
        flags.union(ModifierFlags.intrinsic(for: code))
    }

    /// The best knowledge of where the pointer is: the real position when the caller supplied
    /// one, else our own, else the middle of the streamed display.
    private func position(_ context: InjectionContext) -> CGPoint {
        if let real = context.cursor, wantsCursor(at: context.time) { return real }
        if let cursor { return cursor }
        if let real = context.cursor { return real }
        if let display = context.streamedDisplay, let bounds = context.layout.bounds(of: display) {
            return CGPoint(x: bounds.midX, y: bounds.midY)
        }
        return context.layout.displays.first.map { CGPoint(x: $0.bounds.midX, y: $0.bounds.midY) } ?? .zero
    }

    private mutating func move(to target: CGPoint, rawDelta: CGPoint, context: InjectionContext) -> InjectedEvent {
        cursor = target
        lastMoveTime = context.time
        // The delta fields are whole points; what rounding drops is carried into the next move.
        let wantedX = rawDelta.x + remainder.x
        let wantedY = rawDelta.y + remainder.y
        let deltaX = wantedX.rounded(.toNearestOrAwayFromZero)
        let deltaY = wantedY.rounded(.toNearestOrAwayFromZero)
        remainder = CGPoint(x: wantedX - deltaX, y: wantedY - deltaY)
        let held = buttons.first
        return .mouse(
            held == nil ? .moved : .dragged, at: target, button: held?.button ?? .left, clickCount: held?.clickCount ?? 0,
            deltaX: Int(deltaX), deltaY: Int(deltaY), flags: flags)
    }
}
