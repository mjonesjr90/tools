import RDProtocol

/// A key pressed with modifiers, such as Cmd-Tab: what the Shortcuts menu sends for the
/// combinations iOS keeps for itself.
public struct KeyChord: Sendable, Hashable {
    public var modifiers: ModifierFlags
    public var key: KeyCode

    public init(_ modifiers: ModifierFlags, _ key: KeyCode) {
        self.modifiers = modifiers
        self.key = key
    }

    /// Modifiers down, key down, key up, modifiers up (in reverse).
    public var events: [InputEvent] { Self.events(modifiers: modifiers, key: key) }

    public static func events(modifiers: ModifierFlags, key: KeyCode) -> [InputEvent] {
        events(modifiers: modifiers.keyCodes, key: key)
    }

    /// The same with explicit modifier keys (for a right-hand modifier, say).
    public static func events(modifiers: [KeyCode], key: KeyCode) -> [InputEvent] {
        modifiers.map { .key($0, .down) } + [.key(key, .down), .key(key, .up)] + modifiers.reversed().map { .key($0, .up) }
    }

    public static let appSwitcher = KeyChord(.command, .tab)
    public static let spotlight = KeyChord(.command, .space)
    public static let missionControl = KeyChord(.control, .upArrow)
    public static let appWindows = KeyChord(.control, .downArrow)
    public static let spaceLeft = KeyChord(.control, .leftArrow)
    public static let spaceRight = KeyChord(.control, .rightArrow)
    /// ⌘V: the clipboard panel's Paste ends with it on the Mac (M7).
    public static let paste = KeyChord(.command, .ansiV)
    public static let quit = KeyChord(.command, .ansiQ)
    public static let closeWindow = KeyChord(.command, .ansiW)
    public static let hide = KeyChord(.command, .ansiH)
    public static let forceQuit = KeyChord([.command, .option], .escape)
    public static let screenshot = KeyChord([.command, .shift], .ansi5)
    public static let lockScreen = KeyChord([.command, .control], .ansiQ)
}
