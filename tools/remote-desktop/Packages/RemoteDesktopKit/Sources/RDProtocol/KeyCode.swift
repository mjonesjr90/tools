/// A macOS virtual key code (`kVK_*` in Carbon's `Events.h`). Key codes are positional: `ansiA` is the
/// key where A sits on a US ANSI keyboard, whatever the Mac's active layout types for it.
///
/// Defined here because Carbon does not exist on iOS. A macOS-only test compares every constant
/// with Carbon's. The raw value is on the wire, so codes this build has no name for still pass through.
public struct KeyCode: RawRepresentable, Sendable, Hashable {
    public var rawValue: UInt16
    public init(rawValue: UInt16) { self.rawValue = rawValue }
    public init(_ rawValue: UInt16) { self.rawValue = rawValue }

    public static let ansiA = KeyCode(0x00)
    public static let ansiS = KeyCode(0x01)
    public static let ansiD = KeyCode(0x02)
    public static let ansiF = KeyCode(0x03)
    public static let ansiH = KeyCode(0x04)
    public static let ansiG = KeyCode(0x05)
    public static let ansiZ = KeyCode(0x06)
    public static let ansiX = KeyCode(0x07)
    public static let ansiC = KeyCode(0x08)
    public static let ansiV = KeyCode(0x09)
    public static let ansiB = KeyCode(0x0B)
    public static let ansiQ = KeyCode(0x0C)
    public static let ansiW = KeyCode(0x0D)
    public static let ansiE = KeyCode(0x0E)
    public static let ansiR = KeyCode(0x0F)
    public static let ansiY = KeyCode(0x10)
    public static let ansiT = KeyCode(0x11)
    public static let ansi1 = KeyCode(0x12)
    public static let ansi2 = KeyCode(0x13)
    public static let ansi3 = KeyCode(0x14)
    public static let ansi4 = KeyCode(0x15)
    public static let ansi6 = KeyCode(0x16)
    public static let ansi5 = KeyCode(0x17)
    public static let ansiEqual = KeyCode(0x18)
    public static let ansi9 = KeyCode(0x19)
    public static let ansi7 = KeyCode(0x1A)
    public static let ansiMinus = KeyCode(0x1B)
    public static let ansi8 = KeyCode(0x1C)
    public static let ansi0 = KeyCode(0x1D)
    public static let ansiRightBracket = KeyCode(0x1E)
    public static let ansiO = KeyCode(0x1F)
    public static let ansiU = KeyCode(0x20)
    public static let ansiLeftBracket = KeyCode(0x21)
    public static let ansiI = KeyCode(0x22)
    public static let ansiP = KeyCode(0x23)
    public static let ansiL = KeyCode(0x25)
    public static let ansiJ = KeyCode(0x26)
    public static let ansiQuote = KeyCode(0x27)
    public static let ansiK = KeyCode(0x28)
    public static let ansiSemicolon = KeyCode(0x29)
    public static let ansiBackslash = KeyCode(0x2A)
    public static let ansiComma = KeyCode(0x2B)
    public static let ansiSlash = KeyCode(0x2C)
    public static let ansiN = KeyCode(0x2D)
    public static let ansiM = KeyCode(0x2E)
    public static let ansiPeriod = KeyCode(0x2F)
    public static let ansiGrave = KeyCode(0x32)
    public static let ansiKeypadDecimal = KeyCode(0x41)
    public static let ansiKeypadMultiply = KeyCode(0x43)
    public static let ansiKeypadPlus = KeyCode(0x45)
    public static let ansiKeypadClear = KeyCode(0x47)
    public static let ansiKeypadDivide = KeyCode(0x4B)
    public static let ansiKeypadEnter = KeyCode(0x4C)
    public static let ansiKeypadMinus = KeyCode(0x4E)
    public static let ansiKeypadEquals = KeyCode(0x51)
    public static let ansiKeypad0 = KeyCode(0x52)
    public static let ansiKeypad1 = KeyCode(0x53)
    public static let ansiKeypad2 = KeyCode(0x54)
    public static let ansiKeypad3 = KeyCode(0x55)
    public static let ansiKeypad4 = KeyCode(0x56)
    public static let ansiKeypad5 = KeyCode(0x57)
    public static let ansiKeypad6 = KeyCode(0x58)
    public static let ansiKeypad7 = KeyCode(0x59)
    public static let ansiKeypad8 = KeyCode(0x5B)
    public static let ansiKeypad9 = KeyCode(0x5C)
    public static let `return` = KeyCode(0x24)
    public static let tab = KeyCode(0x30)
    public static let space = KeyCode(0x31)
    public static let delete = KeyCode(0x33)
    public static let escape = KeyCode(0x35)
    public static let command = KeyCode(0x37)
    public static let shift = KeyCode(0x38)
    public static let capsLock = KeyCode(0x39)
    public static let option = KeyCode(0x3A)
    public static let control = KeyCode(0x3B)
    public static let rightCommand = KeyCode(0x36)
    public static let rightShift = KeyCode(0x3C)
    public static let rightOption = KeyCode(0x3D)
    public static let rightControl = KeyCode(0x3E)
    public static let function = KeyCode(0x3F)
    public static let f17 = KeyCode(0x40)
    public static let volumeUp = KeyCode(0x48)
    public static let volumeDown = KeyCode(0x49)
    public static let mute = KeyCode(0x4A)
    public static let f18 = KeyCode(0x4F)
    public static let f19 = KeyCode(0x50)
    public static let f20 = KeyCode(0x5A)
    public static let f5 = KeyCode(0x60)
    public static let f6 = KeyCode(0x61)
    public static let f7 = KeyCode(0x62)
    public static let f3 = KeyCode(0x63)
    public static let f8 = KeyCode(0x64)
    public static let f9 = KeyCode(0x65)
    public static let f11 = KeyCode(0x67)
    public static let f13 = KeyCode(0x69)
    public static let f16 = KeyCode(0x6A)
    public static let f14 = KeyCode(0x6B)
    public static let f10 = KeyCode(0x6D)
    public static let contextualMenu = KeyCode(0x6E)
    public static let f12 = KeyCode(0x6F)
    public static let f15 = KeyCode(0x71)
    public static let help = KeyCode(0x72)
    public static let home = KeyCode(0x73)
    public static let pageUp = KeyCode(0x74)
    public static let forwardDelete = KeyCode(0x75)
    public static let f4 = KeyCode(0x76)
    public static let end = KeyCode(0x77)
    public static let f2 = KeyCode(0x78)
    public static let pageDown = KeyCode(0x79)
    public static let f1 = KeyCode(0x7A)
    public static let leftArrow = KeyCode(0x7B)
    public static let rightArrow = KeyCode(0x7C)
    public static let downArrow = KeyCode(0x7D)
    public static let upArrow = KeyCode(0x7E)
    public static let isoSection = KeyCode(0x0A)
    public static let jisYen = KeyCode(0x5D)
    public static let jisUnderscore = KeyCode(0x5E)
    public static let jisKeypadComma = KeyCode(0x5F)
    public static let jisEisu = KeyCode(0x66)
    public static let jisKana = KeyCode(0x68)

    /// Every named constant with its Carbon name, in header order.
    public static let allNamed: [(name: String, code: KeyCode)] = [
        ("kVK_ANSI_A", .ansiA),
        ("kVK_ANSI_S", .ansiS),
        ("kVK_ANSI_D", .ansiD),
        ("kVK_ANSI_F", .ansiF),
        ("kVK_ANSI_H", .ansiH),
        ("kVK_ANSI_G", .ansiG),
        ("kVK_ANSI_Z", .ansiZ),
        ("kVK_ANSI_X", .ansiX),
        ("kVK_ANSI_C", .ansiC),
        ("kVK_ANSI_V", .ansiV),
        ("kVK_ANSI_B", .ansiB),
        ("kVK_ANSI_Q", .ansiQ),
        ("kVK_ANSI_W", .ansiW),
        ("kVK_ANSI_E", .ansiE),
        ("kVK_ANSI_R", .ansiR),
        ("kVK_ANSI_Y", .ansiY),
        ("kVK_ANSI_T", .ansiT),
        ("kVK_ANSI_1", .ansi1),
        ("kVK_ANSI_2", .ansi2),
        ("kVK_ANSI_3", .ansi3),
        ("kVK_ANSI_4", .ansi4),
        ("kVK_ANSI_6", .ansi6),
        ("kVK_ANSI_5", .ansi5),
        ("kVK_ANSI_Equal", .ansiEqual),
        ("kVK_ANSI_9", .ansi9),
        ("kVK_ANSI_7", .ansi7),
        ("kVK_ANSI_Minus", .ansiMinus),
        ("kVK_ANSI_8", .ansi8),
        ("kVK_ANSI_0", .ansi0),
        ("kVK_ANSI_RightBracket", .ansiRightBracket),
        ("kVK_ANSI_O", .ansiO),
        ("kVK_ANSI_U", .ansiU),
        ("kVK_ANSI_LeftBracket", .ansiLeftBracket),
        ("kVK_ANSI_I", .ansiI),
        ("kVK_ANSI_P", .ansiP),
        ("kVK_ANSI_L", .ansiL),
        ("kVK_ANSI_J", .ansiJ),
        ("kVK_ANSI_Quote", .ansiQuote),
        ("kVK_ANSI_K", .ansiK),
        ("kVK_ANSI_Semicolon", .ansiSemicolon),
        ("kVK_ANSI_Backslash", .ansiBackslash),
        ("kVK_ANSI_Comma", .ansiComma),
        ("kVK_ANSI_Slash", .ansiSlash),
        ("kVK_ANSI_N", .ansiN),
        ("kVK_ANSI_M", .ansiM),
        ("kVK_ANSI_Period", .ansiPeriod),
        ("kVK_ANSI_Grave", .ansiGrave),
        ("kVK_ANSI_KeypadDecimal", .ansiKeypadDecimal),
        ("kVK_ANSI_KeypadMultiply", .ansiKeypadMultiply),
        ("kVK_ANSI_KeypadPlus", .ansiKeypadPlus),
        ("kVK_ANSI_KeypadClear", .ansiKeypadClear),
        ("kVK_ANSI_KeypadDivide", .ansiKeypadDivide),
        ("kVK_ANSI_KeypadEnter", .ansiKeypadEnter),
        ("kVK_ANSI_KeypadMinus", .ansiKeypadMinus),
        ("kVK_ANSI_KeypadEquals", .ansiKeypadEquals),
        ("kVK_ANSI_Keypad0", .ansiKeypad0),
        ("kVK_ANSI_Keypad1", .ansiKeypad1),
        ("kVK_ANSI_Keypad2", .ansiKeypad2),
        ("kVK_ANSI_Keypad3", .ansiKeypad3),
        ("kVK_ANSI_Keypad4", .ansiKeypad4),
        ("kVK_ANSI_Keypad5", .ansiKeypad5),
        ("kVK_ANSI_Keypad6", .ansiKeypad6),
        ("kVK_ANSI_Keypad7", .ansiKeypad7),
        ("kVK_ANSI_Keypad8", .ansiKeypad8),
        ("kVK_ANSI_Keypad9", .ansiKeypad9),
        ("kVK_Return", .return),
        ("kVK_Tab", .tab),
        ("kVK_Space", .space),
        ("kVK_Delete", .delete),
        ("kVK_Escape", .escape),
        ("kVK_Command", .command),
        ("kVK_Shift", .shift),
        ("kVK_CapsLock", .capsLock),
        ("kVK_Option", .option),
        ("kVK_Control", .control),
        ("kVK_RightCommand", .rightCommand),
        ("kVK_RightShift", .rightShift),
        ("kVK_RightOption", .rightOption),
        ("kVK_RightControl", .rightControl),
        ("kVK_Function", .function),
        ("kVK_F17", .f17),
        ("kVK_VolumeUp", .volumeUp),
        ("kVK_VolumeDown", .volumeDown),
        ("kVK_Mute", .mute),
        ("kVK_F18", .f18),
        ("kVK_F19", .f19),
        ("kVK_F20", .f20),
        ("kVK_F5", .f5),
        ("kVK_F6", .f6),
        ("kVK_F7", .f7),
        ("kVK_F3", .f3),
        ("kVK_F8", .f8),
        ("kVK_F9", .f9),
        ("kVK_F11", .f11),
        ("kVK_F13", .f13),
        ("kVK_F16", .f16),
        ("kVK_F14", .f14),
        ("kVK_F10", .f10),
        ("kVK_ContextualMenu", .contextualMenu),
        ("kVK_F12", .f12),
        ("kVK_F15", .f15),
        ("kVK_Help", .help),
        ("kVK_Home", .home),
        ("kVK_PageUp", .pageUp),
        ("kVK_ForwardDelete", .forwardDelete),
        ("kVK_F4", .f4),
        ("kVK_End", .end),
        ("kVK_F2", .f2),
        ("kVK_PageDown", .pageDown),
        ("kVK_F1", .f1),
        ("kVK_LeftArrow", .leftArrow),
        ("kVK_RightArrow", .rightArrow),
        ("kVK_DownArrow", .downArrow),
        ("kVK_UpArrow", .upArrow),
        ("kVK_ISO_Section", .isoSection),
        ("kVK_JIS_Yen", .jisYen),
        ("kVK_JIS_Underscore", .jisUnderscore),
        ("kVK_JIS_KeypadComma", .jisKeypadComma),
        ("kVK_JIS_Eisu", .jisEisu),
        ("kVK_JIS_Kana", .jisKana),
    ]
}

extension KeyCode {
    /// Shift, Control, Option, Command (either side) or fn. Caps Lock is not counted: it toggles.
    public var isModifier: Bool {
        switch self {
        case .shift, .rightShift, .control, .rightControl, .option, .rightOption, .command, .rightCommand, .function:
            true
        default: false
        }
    }
}
