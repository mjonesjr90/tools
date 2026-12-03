import CoreGraphics
import RDProtocol

/// One key of the on-screen keyboard.
public struct KeySpec: Sendable, Equatable, Identifiable {
    public typealias ID = String

    /// Where a key sits in its column. Two half-height keys, `.top` then `.bottom`, share one
    /// column (the up and down arrows of the inverted T).
    public enum Slot: Sendable, Equatable { case full, top, bottom }

    /// Unique within a layout, and stable: `"a"`, `"leftShift"`, `"f1"`.
    public var id: ID
    /// What the key cap shows: `"A"`, `"⌘"`, `"esc"`.
    public var label: String
    /// The second legend, shown above `label`: `"!"` over `"1"`.
    public var shiftedLabel: String?
    /// A spoken name for accessibility: `"Command"`.
    public var name: String
    public var keyCode: KeyCode
    /// Width in key units (a letter key is 1).
    public var width: Double
    public var slot: Slot

    /// Shift, Control, Option, Command and fn latch and lock; everything else is a plain key.
    public var isModifier: Bool { keyCode.isModifier }

    public init(
        id: ID, label: String, shiftedLabel: String? = nil, name: String? = nil, keyCode: KeyCode, width: Double = 1,
        slot: Slot = .full
    ) {
        self.id = id
        self.label = label
        self.shiftedLabel = shiftedLabel
        self.name = name ?? label
        self.keyCode = keyCode
        self.width = width
        self.slot = slot
    }
}

public struct KeyboardRow: Sendable, Equatable {
    public var keys: [KeySpec]
    /// Height relative to a letter row.
    public var height: Double
    /// The Esc/F-key row, which a short keyboard leaves out.
    public var isFunctionRow: Bool

    public init(keys: [KeySpec], height: Double = 1, isFunctionRow: Bool = false) {
        self.keys = keys
        self.height = height
        self.isFunctionRow = isFunctionRow
    }

    /// The row's width in key units. A `.top` key shares its column with the `.bottom` key after it.
    public var width: Double {
        keys.reduce(0) { $0 + ($1.slot == .top ? 0 : $1.width) }
    }
}

/// A key and where to draw it.
public struct KeyFrame: Sendable, Equatable, Identifiable {
    public var key: KeySpec
    public var frame: CGRect
    public var id: KeySpec.ID { key.id }

    public init(key: KeySpec, frame: CGRect) {
        self.key = key
        self.frame = frame
    }
}

/// The rows of an on-screen keyboard. Widths are in units, so a layout scales to any size.
public struct KeyboardLayout: Sendable, Equatable {
    public var name: String
    public var rows: [KeyboardRow]

    public init(name: String, rows: [KeyboardRow]) {
        self.name = name
        self.rows = rows
    }

    public var keys: [KeySpec] { rows.flatMap(\.keys) }

    public func key(id: KeySpec.ID) -> KeySpec? {
        for row in rows {
            if let key = row.keys.first(where: { $0.id == id }) { return key }
        }
        return nil
    }

    /// The widest row, in key units.
    public var width: Double { rows.map(\.width).max() ?? 0 }

    /// Total height in letter-row units.
    public func height(includingFunctionRow: Bool = true) -> Double {
        rows.reduce(0) { $0 + (!includingFunctionRow && $1.isFunctionRow ? 0 : $1.height) }
    }

    /// Lays the keys out to fill `size`. Frames tile the whole area with no gaps; the view insets
    /// each one to draw the key cap, and hit-tests against the un-inset frames.
    public func frames(in size: CGSize, includingFunctionRow: Bool = true) -> [KeyFrame] {
        let totalHeight = height(includingFunctionRow: includingFunctionRow)
        let totalWidth = width
        guard totalHeight > 0, totalWidth > 0, size.width > 0, size.height > 0 else { return [] }
        let unitHeight = size.height / totalHeight
        var result: [KeyFrame] = []
        var y: CGFloat = 0
        for row in rows where includingFunctionRow || !row.isFunctionRow {
            let rowHeight = unitHeight * row.height
            let unitWidth = row.width > 0 ? size.width / row.width : 0
            var x: CGFloat = 0
            for key in row.keys {
                let width = unitWidth * key.width
                switch key.slot {
                case .full:
                    result.append(KeyFrame(key: key, frame: CGRect(x: x, y: y, width: width, height: rowHeight)))
                    x += width
                case .top:
                    result.append(KeyFrame(key: key, frame: CGRect(x: x, y: y, width: width, height: rowHeight / 2)))
                case .bottom:
                    result.append(
                        KeyFrame(key: key, frame: CGRect(x: x, y: y + rowHeight / 2, width: width, height: rowHeight / 2)))
                    x += width
                }
            }
            y += rowHeight
        }
        return result
    }

    /// The key under `point` when the layout fills `size`, or `nil` outside every key.
    public func key(at point: CGPoint, in size: CGSize, includingFunctionRow: Bool = true) -> KeySpec? {
        frames(in: size, includingFunctionRow: includingFunctionRow).first { $0.frame.contains(point) }?.key
    }
}

extension KeyboardLayout {
    private static func letter(_ character: String, _ code: KeyCode) -> KeySpec {
        KeySpec(id: character.lowercased(), label: character, keyCode: code)
    }

    private static func symbol(_ id: String, _ label: String, _ shifted: String, _ name: String, _ code: KeyCode) -> KeySpec {
        KeySpec(id: id, label: label, shiftedLabel: shifted, name: name, keyCode: code)
    }

    private static func arrows(width: Double = 1) -> [KeySpec] {
        [
            KeySpec(id: "leftArrow", label: "←", name: "Left Arrow", keyCode: .leftArrow, width: width),
            KeySpec(id: "upArrow", label: "↑", name: "Up Arrow", keyCode: .upArrow, width: width, slot: .top),
            KeySpec(id: "downArrow", label: "↓", name: "Down Arrow", keyCode: .downArrow, width: width, slot: .bottom),
            KeySpec(id: "rightArrow", label: "→", name: "Right Arrow", keyCode: .rightArrow, width: width),
        ]
    }

    /// The MacBook US ANSI layout: function row, number row, three letter rows, and a bottom row
    /// with fn, Control, Option, Command, Space, Command, Option and the inverted-T arrows.
    /// Every row is 15 units wide. Key codes are positional; the labels assume a US layout on the Mac.
    public static let macANSI: KeyboardLayout = {
        let functionCodes: [KeyCode] = [.f1, .f2, .f3, .f4, .f5, .f6, .f7, .f8, .f9, .f10, .f11, .f12]
        let functionRow =
            [KeySpec(id: "escape", label: "esc", name: "Escape", keyCode: .escape, width: 1.5)]
            + functionCodes.enumerated().map { index, code in
                KeySpec(id: "f\(index + 1)", label: "F\(index + 1)", keyCode: code, width: 1.125)
            }
        let numberRow: [KeySpec] = [
            symbol("grave", "`", "~", "Grave Accent", .ansiGrave),
            symbol("1", "1", "!", "1", .ansi1), symbol("2", "2", "@", "2", .ansi2), symbol("3", "3", "#", "3", .ansi3),
            symbol("4", "4", "$", "4", .ansi4), symbol("5", "5", "%", "5", .ansi5), symbol("6", "6", "^", "6", .ansi6),
            symbol("7", "7", "&", "7", .ansi7), symbol("8", "8", "*", "8", .ansi8), symbol("9", "9", "(", "9", .ansi9),
            symbol("0", "0", ")", "0", .ansi0), symbol("minus", "-", "_", "Minus", .ansiMinus),
            symbol("equal", "=", "+", "Equals", .ansiEqual),
            KeySpec(id: "delete", label: "⌫", name: "Delete", keyCode: .delete, width: 2),
        ]
        let topRow: [KeySpec] =
            [KeySpec(id: "tab", label: "⇥", name: "Tab", keyCode: .tab, width: 2)]
            + [
                letter("Q", .ansiQ), letter("W", .ansiW), letter("E", .ansiE), letter("R", .ansiR), letter("T", .ansiT),
                letter("Y", .ansiY), letter("U", .ansiU), letter("I", .ansiI), letter("O", .ansiO), letter("P", .ansiP),
                symbol("leftBracket", "[", "{", "Left Bracket", .ansiLeftBracket),
                symbol("rightBracket", "]", "}", "Right Bracket", .ansiRightBracket),
                symbol("backslash", "\\", "|", "Backslash", .ansiBackslash),
            ]
        let homeRow: [KeySpec] =
            [KeySpec(id: "capsLock", label: "⇪", name: "Caps Lock", keyCode: .capsLock, width: 1.75)]
            + [
                letter("A", .ansiA), letter("S", .ansiS), letter("D", .ansiD), letter("F", .ansiF), letter("G", .ansiG),
                letter("H", .ansiH), letter("J", .ansiJ), letter("K", .ansiK), letter("L", .ansiL),
                symbol("semicolon", ";", ":", "Semicolon", .ansiSemicolon),
                symbol("quote", "'", "\"", "Quote", .ansiQuote),
                KeySpec(id: "return", label: "⏎", name: "Return", keyCode: .return, width: 2.25),
            ]
        let bottomLetterRow: [KeySpec] =
            [KeySpec(id: "leftShift", label: "⇧", name: "Shift", keyCode: .shift, width: 2.5)]
            + [
                letter("Z", .ansiZ), letter("X", .ansiX), letter("C", .ansiC), letter("V", .ansiV), letter("B", .ansiB),
                letter("N", .ansiN), letter("M", .ansiM),
                symbol("comma", ",", "<", "Comma", .ansiComma), symbol("period", ".", ">", "Period", .ansiPeriod),
                symbol("slash", "/", "?", "Slash", .ansiSlash),
                KeySpec(id: "rightShift", label: "⇧", name: "Right Shift", keyCode: .rightShift, width: 2.5),
            ]
        let modifierRow: [KeySpec] =
            [
                KeySpec(id: "function", label: "fn", name: "Function", keyCode: .function),
                KeySpec(id: "leftControl", label: "⌃", name: "Control", keyCode: .control),
                KeySpec(id: "leftOption", label: "⌥", name: "Option", keyCode: .option),
                KeySpec(id: "leftCommand", label: "⌘", name: "Command", keyCode: .command, width: 1.25),
                KeySpec(id: "space", label: "", name: "Space", keyCode: .space, width: 5.5),
                KeySpec(id: "rightCommand", label: "⌘", name: "Right Command", keyCode: .rightCommand, width: 1.25),
                KeySpec(id: "rightOption", label: "⌥", name: "Right Option", keyCode: .rightOption),
            ] + arrows()
        return KeyboardLayout(
            name: "macANSI",
            rows: [
                KeyboardRow(keys: functionRow, height: 0.7, isFunctionRow: true),
                KeyboardRow(keys: numberRow), KeyboardRow(keys: topRow), KeyboardRow(keys: homeRow),
                KeyboardRow(keys: bottomLetterRow), KeyboardRow(keys: modifierRow),
            ])
    }()

    /// One row of the keys a touch keyboard lacks: Esc, Tab, the modifiers and the arrows.
    public static let compact = KeyboardLayout(
        name: "compact",
        rows: [
            KeyboardRow(
                keys: [
                    KeySpec(id: "escape", label: "esc", name: "Escape", keyCode: .escape, width: 1.25),
                    KeySpec(id: "tab", label: "⇥", name: "Tab", keyCode: .tab, width: 1.25),
                    KeySpec(id: "leftShift", label: "⇧", name: "Shift", keyCode: .shift, width: 1.25),
                    KeySpec(id: "leftControl", label: "⌃", name: "Control", keyCode: .control, width: 1.25),
                    KeySpec(id: "leftOption", label: "⌥", name: "Option", keyCode: .option, width: 1.25),
                    KeySpec(id: "leftCommand", label: "⌘", name: "Command", keyCode: .command, width: 1.25),
                ] + arrows())
        ])
}
