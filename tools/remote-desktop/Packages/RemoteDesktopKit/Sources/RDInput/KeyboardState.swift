import Foundation
import RDProtocol

public enum KeyboardOutput: Sendable, Equatable {
    case input(InputEvent)
    case haptic(HapticKind)
}

/// What the on-screen keyboard's touches mean: which keys are down, modifier latching and
/// locking, chords, and key repeat. Pure; the view hit-tests touches to key IDs and draws.
///
/// Modifiers (Shift, Control, Option, Command, fn):
/// - **tap** latches it for the next key: the modifier goes down on the Mac at once and comes up
///   after the next non-modifier key is released (or when it is tapped again later). A latched
///   modifier also applies to a click on the trackpad meanwhile.
/// - **double-tap** locks it until it is tapped again.
/// - **hold** it while pressing another key for a plain chord; it comes up when the finger lifts.
public struct KeyboardState: Sendable {
    public let layout: KeyboardLayout
    /// A second tap on a latched modifier within this time locks it.
    public var doubleTapInterval: TimeInterval
    public var repeater: KeyRepeater

    private enum Modifier: Equatable {
        /// A finger is on it. `chord`: another key was pressed meanwhile. `locks`: this press is
        /// the second tap of a double tap. `wasOn`: it was latched or locked before this press.
        case held(chord: Bool, locks: Bool, wasOn: Bool)
        case latched(since: TimeInterval)
        case locked
    }

    /// Which key each live touch is holding.
    private var touches: [Int: KeySpec.ID] = [:]
    private var modifiers: [KeySpec.ID: Modifier] = [:]

    /// The keys with a finger on them.
    public private(set) var pressed: Set<KeySpec.ID> = []
    /// Modifier keys latched for the next key.
    public private(set) var latched: Set<KeySpec.ID> = []
    /// Modifier keys locked until tapped again.
    public private(set) var locked: Set<KeySpec.ID> = []

    public init(layout: KeyboardLayout = .macANSI, repeater: KeyRepeater = .init(), doubleTapInterval: TimeInterval = 0.35) {
        self.layout = layout
        self.repeater = repeater
        self.doubleTapInterval = doubleTapInterval
    }

    /// True while `tick(time:)` must be called every frame (a key is held and may repeat).
    public var needsTicks: Bool { repeater.needsTicks }

    /// True if anything is down on the Mac because of this keyboard.
    public var hasActiveKeys: Bool { !pressed.isEmpty || !modifiers.isEmpty }

    /// A finger landed on `key`. A second finger on a key that is already down is ignored.
    public mutating func press(_ key: KeySpec.ID, touch: Int, time: TimeInterval) -> [KeyboardOutput] {
        guard touches[touch] == nil, !pressed.contains(key), let spec = layout.key(id: key) else { return [] }
        touches[touch] = key
        pressed.insert(key)
        var out: [KeyboardOutput] = [.haptic(.keyDown)]
        if spec.isModifier {
            switch modifiers[key] {
            case nil:
                modifiers[key] = .held(chord: false, locks: false, wasOn: false)
                out.append(.input(.key(spec.keyCode, .down)))
            case .latched(let since):
                modifiers[key] = .held(chord: false, locks: time - since <= doubleTapInterval, wasOn: true)
            case .locked:
                modifiers[key] = .held(chord: false, locks: false, wasOn: true)
            case .held:
                break
            }
        } else {
            for (id, state) in modifiers {
                if case .held(_, let locks, let wasOn) = state { modifiers[id] = .held(chord: true, locks: locks, wasOn: wasOn) }
            }
            out.append(.input(.key(spec.keyCode, .down)))
            repeater.keyDown(spec.keyCode, time: time)
        }
        publish()
        return out
    }

    /// The finger lifted.
    public mutating func release(touch: Int, time: TimeInterval) -> [KeyboardOutput] {
        end(touch: touch, time: time, slidOff: false)
    }

    /// The finger moved. Sliding off its key (onto another key, or `nil` for none) releases the
    /// key; the finger then does nothing more until it lifts. Staying on the key changes nothing.
    public mutating func move(touch: Int, to key: KeySpec.ID?, time: TimeInterval) -> [KeyboardOutput] {
        guard let current = touches[touch], current != key else { return [] }
        return end(touch: touch, time: time, slidOff: true)
    }

    /// Key repeat. Call once per display frame while `needsTicks`.
    public mutating func tick(time: TimeInterval) -> [KeyboardOutput] {
        repeater.tick(time: time).map { .input($0) }
    }

    /// Forgets everything (the keyboard was hidden, the app went to the background).
    /// - Returns: One `.releaseAll` if anything was down, which also releases trackpad buttons.
    public mutating func releaseAll() -> [KeyboardOutput] {
        let wasActive = hasActiveKeys
        touches.removeAll()
        modifiers.removeAll()
        pressed.removeAll()
        repeater.reset()
        publish()
        return wasActive ? [.input(.releaseAll)] : []
    }

    private mutating func end(touch: Int, time: TimeInterval, slidOff: Bool) -> [KeyboardOutput] {
        guard let key = touches.removeValue(forKey: touch), let spec = layout.key(id: key) else { return [] }
        pressed.remove(key)
        var out: [KeyboardOutput] = []
        if spec.isModifier {
            guard case .held(let chord, let locks, let wasOn) = modifiers[key] else { return [] }
            if !chord, !slidOff, locks {
                modifiers[key] = .locked
                out.append(.haptic(.modifierLatch))
            } else if !chord, !slidOff, !wasOn {
                modifiers[key] = .latched(since: time)
                out.append(.haptic(.modifierLatch))
            } else {
                // Used in a chord, slid off, or tapped while already on: it comes up.
                modifiers[key] = nil
                out.append(.input(.key(spec.keyCode, .up)))
            }
        } else {
            out.append(.input(.key(spec.keyCode, .up)))
            repeater.keyUp(spec.keyCode)
            // The key the latched modifiers were waiting for has been typed.
            for id in layout.keys.map(\.id) {
                guard case .latched = modifiers[id], let modifier = layout.key(id: id) else { continue }
                modifiers[id] = nil
                out.append(.input(.key(modifier.keyCode, .up)))
            }
        }
        publish()
        return out
    }

    private mutating func publish() {
        var latched: Set<KeySpec.ID> = []
        var locked: Set<KeySpec.ID> = []
        for (id, state) in modifiers {
            switch state {
            case .latched: latched.insert(id)
            case .locked: locked.insert(id)
            case .held: break
            }
        }
        self.latched = latched
        self.locked = locked
    }
}
