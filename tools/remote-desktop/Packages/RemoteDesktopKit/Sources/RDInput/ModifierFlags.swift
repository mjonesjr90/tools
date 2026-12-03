import RDProtocol

/// The modifier state stamped on an injected event. Mirrors the `CGEventFlags` masks the Mac sink sets.
public struct ModifierFlags: OptionSet, Sendable, Hashable {
    public var rawValue: UInt8
    public init(rawValue: UInt8) { self.rawValue = rawValue }

    public static let shift = ModifierFlags(rawValue: 1 << 0)
    public static let control = ModifierFlags(rawValue: 1 << 1)
    public static let option = ModifierFlags(rawValue: 1 << 2)
    public static let command = ModifierFlags(rawValue: 1 << 3)
    public static let capsLock = ModifierFlags(rawValue: 1 << 4)
    /// The fn key, and also set by macOS on arrow, navigation and function keys.
    public static let function = ModifierFlags(rawValue: 1 << 5)
    /// Set on keypad and arrow keys.
    public static let numericPad = ModifierFlags(rawValue: 1 << 6)

    /// The flag a held modifier key contributes, or `nil` for any other key.
    public static func modifier(for key: KeyCode) -> ModifierFlags? {
        switch key {
        case .shift, .rightShift: .shift
        case .control, .rightControl: .control
        case .option, .rightOption: .option
        case .command, .rightCommand: .command
        case .function: .function
        default: nil
        }
    }

    /// Flags a key carries by itself on a real keyboard, held modifiers aside.
    public static func intrinsic(for key: KeyCode) -> ModifierFlags {
        switch key {
        case .leftArrow, .rightArrow, .upArrow, .downArrow:
            [.numericPad, .function]
        case .ansiKeypad0, .ansiKeypad1, .ansiKeypad2, .ansiKeypad3, .ansiKeypad4, .ansiKeypad5, .ansiKeypad6,
            .ansiKeypad7, .ansiKeypad8, .ansiKeypad9, .ansiKeypadDecimal, .ansiKeypadMultiply, .ansiKeypadPlus,
            .ansiKeypadClear, .ansiKeypadDivide, .ansiKeypadEnter, .ansiKeypadMinus, .ansiKeypadEquals,
            .jisKeypadComma:
            .numericPad
        case .f1, .f2, .f3, .f4, .f5, .f6, .f7, .f8, .f9, .f10, .f11, .f12, .f13, .f14, .f15, .f16, .f17, .f18,
            .f19, .f20, .home, .end, .pageUp, .pageDown, .forwardDelete, .help:
            .function
        default:
            []
        }
    }

    /// The (left-hand) key that produces each flag in `self`, in the order they should go down:
    /// control, option, shift, command, fn.
    public var keyCodes: [KeyCode] {
        var keys: [KeyCode] = []
        if contains(.control) { keys.append(.control) }
        if contains(.option) { keys.append(.option) }
        if contains(.shift) { keys.append(.shift) }
        if contains(.command) { keys.append(.command) }
        if contains(.function) { keys.append(.function) }
        return keys
    }
}
