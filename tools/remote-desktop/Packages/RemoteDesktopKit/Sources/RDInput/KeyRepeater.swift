import Foundation
import RDProtocol

/// Key repeat, generated on the client (iOS never repeats a `UIPress`, and a repeat that comes
/// from the phone stops when the phone does). Only the newest non-modifier key repeats.
///
/// Tell it about every key down and up, and call `tick(time:)` once per display frame while `needsTicks`.
public struct KeyRepeater: Sendable {
    /// How long a key is held before it starts repeating.
    public var initialDelay: TimeInterval
    /// The time between repeats.
    public var interval: TimeInterval

    private var key: KeyCode?
    private var nextRepeat: TimeInterval = 0

    public init(initialDelay: TimeInterval = 0.375, interval: TimeInterval = 0.05) {
        self.initialDelay = initialDelay
        self.interval = interval
    }

    public var needsTicks: Bool { key != nil }
    /// The key that is repeating or about to.
    public var repeatingKey: KeyCode? { key }

    public mutating func keyDown(_ code: KeyCode, time: TimeInterval) {
        // A modifier going down neither repeats nor stops the key that is repeating.
        guard !code.isModifier, code != .capsLock else { return }
        key = code
        nextRepeat = time + initialDelay
    }

    public mutating func keyUp(_ code: KeyCode) {
        if key == code { key = nil }
    }

    public mutating func reset() {
        key = nil
    }

    /// - Returns: A `.key(code, .repeat)` when one is due. At most one per call, so a late tick
    ///   never produces a burst.
    public mutating func tick(time: TimeInterval) -> [InputEvent] {
        guard let key, time >= nextRepeat else { return [] }
        // Keep the cadence when on time; after a late tick, start it again from now.
        nextRepeat = nextRepeat + interval > time ? nextRepeat + interval : time + interval
        return [.key(key, .repeat)]
    }
}
