import RDProtocol

/// USB HID keyboard usages (page 0x07, what `UIKeyboardHIDUsage` raw values are) → macOS virtual key codes.
public enum HIDKeyMap {
    /// The key code for a HID usage, or `nil` for a usage with no Mac equivalent.
    public static func keyCode(hidUsage: UInt16) -> KeyCode? {
        table[hidUsage] ?? aliases[hidUsage]
    }

    /// One usage per key code.
    public static let table: [UInt16: KeyCode] = [
        0x04: .ansiA, 0x05: .ansiB, 0x06: .ansiC, 0x07: .ansiD, 0x08: .ansiE, 0x09: .ansiF, 0x0A: .ansiG,
        0x0B: .ansiH, 0x0C: .ansiI, 0x0D: .ansiJ, 0x0E: .ansiK, 0x0F: .ansiL, 0x10: .ansiM, 0x11: .ansiN,
        0x12: .ansiO, 0x13: .ansiP, 0x14: .ansiQ, 0x15: .ansiR, 0x16: .ansiS, 0x17: .ansiT, 0x18: .ansiU,
        0x19: .ansiV, 0x1A: .ansiW, 0x1B: .ansiX, 0x1C: .ansiY, 0x1D: .ansiZ,
        0x1E: .ansi1, 0x1F: .ansi2, 0x20: .ansi3, 0x21: .ansi4, 0x22: .ansi5, 0x23: .ansi6, 0x24: .ansi7,
        0x25: .ansi8, 0x26: .ansi9, 0x27: .ansi0,
        0x28: .return, 0x29: .escape, 0x2A: .delete, 0x2B: .tab, 0x2C: .space, 0x2D: .ansiMinus, 0x2E: .ansiEqual,
        0x2F: .ansiLeftBracket, 0x30: .ansiRightBracket, 0x31: .ansiBackslash, 0x33: .ansiSemicolon,
        0x34: .ansiQuote, 0x35: .ansiGrave, 0x36: .ansiComma, 0x37: .ansiPeriod, 0x38: .ansiSlash, 0x39: .capsLock,
        0x3A: .f1, 0x3B: .f2, 0x3C: .f3, 0x3D: .f4, 0x3E: .f5, 0x3F: .f6, 0x40: .f7, 0x41: .f8, 0x42: .f9,
        0x43: .f10, 0x44: .f11, 0x45: .f12,
        0x49: .help, 0x4A: .home, 0x4B: .pageUp, 0x4C: .forwardDelete, 0x4D: .end, 0x4E: .pageDown,
        0x4F: .rightArrow, 0x50: .leftArrow, 0x51: .downArrow, 0x52: .upArrow,
        0x53: .ansiKeypadClear, 0x54: .ansiKeypadDivide, 0x55: .ansiKeypadMultiply, 0x56: .ansiKeypadMinus,
        0x57: .ansiKeypadPlus, 0x58: .ansiKeypadEnter, 0x59: .ansiKeypad1, 0x5A: .ansiKeypad2, 0x5B: .ansiKeypad3,
        0x5C: .ansiKeypad4, 0x5D: .ansiKeypad5, 0x5E: .ansiKeypad6, 0x5F: .ansiKeypad7, 0x60: .ansiKeypad8,
        0x61: .ansiKeypad9, 0x62: .ansiKeypad0, 0x63: .ansiKeypadDecimal,
        0x64: .isoSection, 0x65: .contextualMenu, 0x67: .ansiKeypadEquals,
        0x68: .f13, 0x69: .f14, 0x6A: .f15, 0x6B: .f16, 0x6C: .f17, 0x6D: .f18, 0x6E: .f19, 0x6F: .f20,
        0x7F: .mute, 0x80: .volumeUp, 0x81: .volumeDown,
        0x85: .jisKeypadComma, 0x87: .jisUnderscore, 0x89: .jisYen, 0x90: .jisKana, 0x91: .jisEisu,
        0xE0: .control, 0xE1: .shift, 0xE2: .option, 0xE3: .command,
        0xE4: .rightControl, 0xE5: .rightShift, 0xE6: .rightOption, 0xE7: .rightCommand,
    ]

    /// Second usages for a key code already in `table`: PC keys a Mac treats as something else.
    public static let aliases: [UInt16: KeyCode] = [
        0x32: .ansiBackslash,  // non-US # and ~
        0x46: .f13,  // Print Screen
        0x47: .f14,  // Scroll Lock
        0x48: .f15,  // Pause
    ]
}
