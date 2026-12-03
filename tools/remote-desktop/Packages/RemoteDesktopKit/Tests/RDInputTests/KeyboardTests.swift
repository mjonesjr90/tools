import CoreGraphics
import Foundation
import RDProtocol
import Testing
@testable import RDInput

extension Array where Element == KeyboardOutput {
    var inputs: [InputEvent] {
        compactMap { if case .input(let event) = $0 { event } else { nil } }
    }
    var haptics: [HapticKind] {
        compactMap { if case .haptic(let kind) = $0 { kind } else { nil } }
    }
}

@Suite struct HIDKeyMapTests {
    @Test func everyMappedUsage() {
        #expect(HIDKeyMap.keyCode(hidUsage: 0x04) == .ansiA)
        #expect(HIDKeyMap.keyCode(hidUsage: 0x1D) == .ansiZ)
        #expect(HIDKeyMap.keyCode(hidUsage: 0x1E) == .ansi1)
        #expect(HIDKeyMap.keyCode(hidUsage: 0x27) == .ansi0)
        #expect(HIDKeyMap.keyCode(hidUsage: 0x28) == .return)
        #expect(HIDKeyMap.keyCode(hidUsage: 0x2A) == .delete)
        #expect(HIDKeyMap.keyCode(hidUsage: 0x4C) == .forwardDelete)
        #expect(HIDKeyMap.keyCode(hidUsage: 0x4F) == .rightArrow)
        #expect(HIDKeyMap.keyCode(hidUsage: 0x52) == .upArrow)
        #expect(HIDKeyMap.keyCode(hidUsage: 0x3A) == .f1)
        #expect(HIDKeyMap.keyCode(hidUsage: 0x45) == .f12)
        #expect(HIDKeyMap.keyCode(hidUsage: 0xE0) == .control)
        #expect(HIDKeyMap.keyCode(hidUsage: 0xE3) == .command)
        #expect(HIDKeyMap.keyCode(hidUsage: 0xE7) == .rightCommand)
        #expect(HIDKeyMap.keyCode(hidUsage: 0x46) == .f13)
        #expect(HIDKeyMap.keyCode(hidUsage: 0x00) == nil)
        #expect(HIDKeyMap.keyCode(hidUsage: 0x03) == nil)
        #expect(HIDKeyMap.keyCode(hidUsage: 0xE8) == nil)
        // Every letter, digit and modifier usage is covered, and every target is a named key code.
        let named = Set(KeyCode.allNamed.map(\.code))
        for usage in Array(0x04...0x31) + Array(0x33...0x45) + Array(0x4A...0x63) + Array(0xE0...0xE7) {
            let code = HIDKeyMap.keyCode(hidUsage: UInt16(usage))
            #expect(code != nil, "usage \(usage)")
            if let code { #expect(named.contains(code)) }
        }
    }

    @Test func noDuplicateTargets() {
        #expect(Set(HIDKeyMap.table.values).count == HIDKeyMap.table.count)
        // Aliases are second usages for keys the table already has, never new usages for old ones.
        for (usage, code) in HIDKeyMap.aliases {
            #expect(HIDKeyMap.table[usage] == nil)
            #expect(HIDKeyMap.table.values.contains(code))
        }
    }
}

@Suite struct KeyRepeaterTests {
    @Test func repeatsAfterTheDelayThenAtTheInterval() {
        var repeater = KeyRepeater()
        repeater.keyDown(.ansiA, time: 0)
        #expect(repeater.needsTicks)
        #expect(repeater.tick(time: 0.3).isEmpty)
        #expect(repeater.tick(time: 0.375) == [.key(.ansiA, .repeat)])
        #expect(repeater.tick(time: 0.4).isEmpty)
        #expect(repeater.tick(time: 0.425) == [.key(.ansiA, .repeat)])
        #expect(repeater.tick(time: 0.475) == [.key(.ansiA, .repeat)])
        repeater.keyUp(.ansiA)
        #expect(!repeater.needsTicks)
        #expect(repeater.tick(time: 1).isEmpty)
    }

    @Test func aLateTickGivesOneRepeatNotABurst() {
        var repeater = KeyRepeater()
        repeater.keyDown(.ansiA, time: 0)
        #expect(repeater.tick(time: 2).count == 1)
        #expect(repeater.tick(time: 2.01).isEmpty)
        #expect(repeater.tick(time: 2.05).count == 1)
    }

    @Test func onlyTheNewestNonModifierKeyRepeats() {
        var repeater = KeyRepeater()
        repeater.keyDown(.ansiA, time: 0)
        repeater.keyDown(.ansiB, time: 0.2)
        #expect(repeater.tick(time: 0.4).isEmpty)
        #expect(repeater.tick(time: 0.6) == [.key(.ansiB, .repeat)])
        // Releasing the older key changes nothing; releasing the newest stops (no fallback).
        repeater.keyUp(.ansiA)
        #expect(repeater.repeatingKey == .ansiB)
        repeater.keyUp(.ansiB)
        #expect(repeater.repeatingKey == nil)

        // Modifiers neither repeat nor interrupt.
        repeater.keyDown(.shift, time: 1)
        #expect(!repeater.needsTicks)
        repeater.keyDown(.leftArrow, time: 1)
        repeater.keyDown(.command, time: 1.1)
        repeater.keyDown(.capsLock, time: 1.1)
        #expect(repeater.tick(time: 1.4) == [.key(.leftArrow, .repeat)])
        repeater.reset()
        #expect(!repeater.needsTicks)
    }
}

@Suite struct KeyChordTests {
    @Test func modifiersWrapTheKey() {
        #expect(
            KeyChord.events(modifiers: .command, key: .tab)
                == [.key(.command, .down), .key(.tab, .down), .key(.tab, .up), .key(.command, .up)])
        #expect(
            KeyChord([.command, .shift, .control], .ansi4).events == [
                .key(.control, .down), .key(.shift, .down), .key(.command, .down), .key(.ansi4, .down), .key(.ansi4, .up),
                .key(.command, .up), .key(.shift, .up), .key(.control, .up),
            ])
        #expect(KeyChord.events(modifiers: [], key: .escape) == [.key(.escape, .down), .key(.escape, .up)])
        #expect(KeyChord.events(modifiers: [.rightOption], key: .ansiE).first == .key(.rightOption, .down))
        #expect(KeyChord.appSwitcher == KeyChord(.command, .tab))
    }
}

@Suite struct KeyboardLayoutTests {
    @Test(arguments: [KeyboardLayout.macANSI, .compact])
    func idsAreUniqueAndEveryKeyHasACode(layout: KeyboardLayout) {
        let keys = layout.keys
        #expect(Set(keys.map(\.id)).count == keys.count)
        #expect(Set(keys.map(\.keyCode)).count == keys.count)
        let named = Set(KeyCode.allNamed.map(\.code))
        for key in keys {
            #expect(named.contains(key.keyCode), "\(key.id)")
            #expect(key.width > 0)
            #expect(!key.name.isEmpty)
            #expect(layout.key(id: key.id) == key)
        }
        #expect(layout.key(id: "nope") == nil)
    }

    @Test func rowWidthsAreEqual() {
        for row in KeyboardLayout.macANSI.rows {
            #expect(abs(row.width - 15) < 0.0001)
        }
        #expect(KeyboardLayout.macANSI.width == 15)
        #expect(KeyboardLayout.macANSI.rows.count == 6)
        #expect(KeyboardLayout.macANSI.rows.filter(\.isFunctionRow).count == 1)
    }

    @Test func macANSIHasTheMacBookKeys() {
        let layout = KeyboardLayout.macANSI
        #expect(layout.rows[0].keys.map(\.id) == ["escape"] + (1...12).map { "f\($0)" })
        #expect(
            layout.rows[5].keys.map(\.keyCode) == [
                .function, .control, .option, .command, .space, .rightCommand, .rightOption, .leftArrow, .upArrow,
                .downArrow, .rightArrow,
            ])
        #expect(layout.key(id: "a")?.keyCode == .ansiA)
        #expect(layout.key(id: "1")?.shiftedLabel == "!")
        #expect(layout.keys.filter(\.isModifier).count == 8)
        #expect(layout.key(id: "capsLock")?.isModifier == false)
    }

    @Test func framesTileTheAreaAndHitTest() throws {
        let layout = KeyboardLayout.macANSI
        let size = CGSize(width: 750, height: 285)  // 50 pt per unit; 5.7 row units → 50 pt per row
        let frames = layout.frames(in: size)
        #expect(frames.count == layout.keys.count)
        let area = frames.reduce(0) { $0 + $1.frame.width * $1.frame.height }
        #expect(abs(area - 750 * 285) < 0.01)
        let escape = try #require(frames.first { $0.id == "escape" })
        #expect(escape.frame == CGRect(x: 0, y: 0, width: 75, height: 35))
        let up = try #require(frames.first { $0.id == "upArrow" })
        let down = try #require(frames.first { $0.id == "downArrow" })
        #expect(up.frame == CGRect(x: 650, y: 235, width: 50, height: 25))
        #expect(down.frame == CGRect(x: 650, y: 260, width: 50, height: 25))
        #expect(layout.key(at: CGPoint(x: 10, y: 10), in: size)?.id == "escape")
        #expect(layout.key(at: CGPoint(x: 675, y: 270), in: size)?.id == "downArrow")
        #expect(layout.key(at: CGPoint(x: 375, y: 270), in: size)?.id == "space")
        #expect(layout.key(at: CGPoint(x: 800, y: 10), in: size) == nil)

        // Without the function row the same area holds five rows.
        let short = layout.frames(in: CGSize(width: 750, height: 250), includingFunctionRow: false)
        #expect(short.count == layout.keys.count - 13)
        #expect(short.first?.id == "grave")
        #expect(short.first?.frame == CGRect(x: 0, y: 0, width: 50, height: 50))
        #expect(layout.frames(in: .zero).isEmpty)
    }
}

@Suite struct KeyboardStateTests {
    @Test func plainKeyGoesDownAndUpAndRepeats() {
        var keyboard = KeyboardState()
        let down = keyboard.press("a", touch: 1, time: 0)
        #expect(down.inputs == [.key(.ansiA, .down)])
        #expect(down.haptics == [.keyDown])
        #expect(keyboard.pressed == ["a"])
        #expect(keyboard.needsTicks)
        #expect(keyboard.tick(time: 0.2).isEmpty)
        #expect(keyboard.tick(time: 0.4).inputs == [.key(.ansiA, .repeat)])
        #expect(keyboard.release(touch: 1, time: 0.5).inputs == [.key(.ansiA, .up)])
        #expect(keyboard.pressed.isEmpty && !keyboard.needsTicks && !keyboard.hasActiveKeys)
        // Unknown keys and unknown touches do nothing.
        #expect(keyboard.press("nope", touch: 2, time: 1).isEmpty)
        #expect(keyboard.release(touch: 9, time: 1).isEmpty)
    }

    @Test func tappedModifierLatchesForOneKey() {
        var keyboard = KeyboardState()
        #expect(keyboard.press("leftCommand", touch: 1, time: 0).inputs == [.key(.command, .down)])
        let latch = keyboard.release(touch: 1, time: 0.1)
        #expect(latch.inputs.isEmpty)
        #expect(latch.haptics == [.modifierLatch])
        #expect(keyboard.latched == ["leftCommand"])
        #expect(keyboard.locked.isEmpty)

        #expect(keyboard.press("c", touch: 2, time: 1).inputs == [.key(.ansiC, .down)])
        #expect(keyboard.latched == ["leftCommand"])
        // On the wire: modifier down, key down, key up, modifier up.
        #expect(keyboard.release(touch: 2, time: 1.1).inputs == [.key(.ansiC, .up), .key(.command, .up)])
        #expect(keyboard.latched.isEmpty && !keyboard.hasActiveKeys)
    }

    @Test func twoLatchedModifiersBothApply() {
        var keyboard = KeyboardState()
        _ = keyboard.press("leftShift", touch: 1, time: 0)
        _ = keyboard.release(touch: 1, time: 0.1)
        _ = keyboard.press("leftCommand", touch: 1, time: 2)
        _ = keyboard.release(touch: 1, time: 2.1)
        #expect(keyboard.latched == ["leftShift", "leftCommand"])
        _ = keyboard.press("z", touch: 1, time: 3)
        #expect(keyboard.release(touch: 1, time: 3.1).inputs == [.key(.ansiZ, .up), .key(.shift, .up), .key(.command, .up)])
    }

    @Test func doubleTapLocksUntilTappedAgain() {
        var keyboard = KeyboardState()
        _ = keyboard.press("leftShift", touch: 1, time: 0)
        _ = keyboard.release(touch: 1, time: 0.08)
        #expect(keyboard.press("leftShift", touch: 1, time: 0.2).inputs.isEmpty)
        let lock = keyboard.release(touch: 1, time: 0.28)
        #expect(lock.inputs.isEmpty)
        #expect(keyboard.locked == ["leftShift"] && keyboard.latched.isEmpty)

        // Keys come and go; Shift stays down.
        _ = keyboard.press("a", touch: 1, time: 1)
        #expect(keyboard.release(touch: 1, time: 1.1).inputs == [.key(.ansiA, .up)])
        _ = keyboard.press("b", touch: 1, time: 1.2)
        #expect(keyboard.release(touch: 1, time: 1.3).inputs == [.key(.ansiB, .up)])
        #expect(keyboard.locked == ["leftShift"])

        #expect(keyboard.press("leftShift", touch: 1, time: 2).inputs.isEmpty)
        #expect(keyboard.release(touch: 1, time: 2.1).inputs == [.key(.shift, .up)])
        #expect(keyboard.locked.isEmpty && !keyboard.hasActiveKeys)
    }

    @Test func aSlowSecondTapUnlatchesInsteadOfLocking() {
        var keyboard = KeyboardState()
        _ = keyboard.press("leftOption", touch: 1, time: 0)
        _ = keyboard.release(touch: 1, time: 0.1)
        _ = keyboard.press("leftOption", touch: 1, time: 2)
        #expect(keyboard.release(touch: 1, time: 2.1).inputs == [.key(.option, .up)])
        #expect(keyboard.latched.isEmpty && keyboard.locked.isEmpty)
    }

    @Test func heldModifierWithAnotherFingerIsAPlainChord() {
        var keyboard = KeyboardState()
        var events = keyboard.press("leftCommand", touch: 1, time: 0).inputs
        events += keyboard.press("c", touch: 2, time: 0.3).inputs
        events += keyboard.release(touch: 2, time: 0.4).inputs
        events += keyboard.press("v", touch: 2, time: 0.5).inputs
        events += keyboard.release(touch: 2, time: 0.6).inputs
        #expect(keyboard.pressed == ["leftCommand"])
        events += keyboard.release(touch: 1, time: 0.7).inputs
        #expect(
            events == [
                .key(.command, .down), .key(.ansiC, .down), .key(.ansiC, .up), .key(.ansiV, .down), .key(.ansiV, .up),
                .key(.command, .up),
            ])
        #expect(keyboard.latched.isEmpty && !keyboard.hasActiveKeys)
    }

    @Test func slidingOffAKeyReleasesIt() {
        var keyboard = KeyboardState()
        _ = keyboard.press("a", touch: 1, time: 0)
        #expect(keyboard.move(touch: 1, to: "a", time: 0.1).isEmpty)
        #expect(keyboard.move(touch: 1, to: "s", time: 0.2).inputs == [.key(.ansiA, .up)])
        #expect(keyboard.pressed.isEmpty && !keyboard.needsTicks)
        // The finger is spent: it presses nothing else and its lift does nothing.
        #expect(keyboard.move(touch: 1, to: "d", time: 0.3).isEmpty)
        #expect(keyboard.release(touch: 1, time: 0.4).isEmpty)

        // Sliding off a modifier cancels it instead of latching.
        _ = keyboard.press("leftShift", touch: 2, time: 1)
        #expect(keyboard.move(touch: 2, to: nil, time: 1.1).inputs == [.key(.shift, .up)])
        #expect(keyboard.latched.isEmpty && !keyboard.hasActiveKeys)
    }

    @Test func aSecondFingerOnAHeldKeyIsIgnored() {
        var keyboard = KeyboardState()
        _ = keyboard.press("a", touch: 1, time: 0)
        #expect(keyboard.press("a", touch: 2, time: 0.1).isEmpty)
        #expect(keyboard.release(touch: 2, time: 0.2).isEmpty)
        #expect(keyboard.release(touch: 1, time: 0.3).inputs == [.key(.ansiA, .up)])
    }

    @Test func releaseAllForgetsEverything() {
        var keyboard = KeyboardState()
        #expect(keyboard.releaseAll().isEmpty)
        _ = keyboard.press("leftCommand", touch: 1, time: 0)
        _ = keyboard.release(touch: 1, time: 0.1)
        _ = keyboard.press("a", touch: 2, time: 0.2)
        #expect(keyboard.releaseAll().inputs == [.releaseAll])
        #expect(keyboard.pressed.isEmpty && keyboard.latched.isEmpty && !keyboard.needsTicks && !keyboard.hasActiveKeys)
        #expect(keyboard.release(touch: 2, time: 0.3).isEmpty)
        #expect(keyboard.releaseAll().isEmpty)
    }

    @Test func capsLockIsAPlainKey() {
        var keyboard = KeyboardState()
        #expect(keyboard.press("capsLock", touch: 1, time: 0).inputs == [.key(.capsLock, .down)])
        #expect(!keyboard.needsTicks)
        #expect(keyboard.release(touch: 1, time: 0.1).inputs == [.key(.capsLock, .up)])
        #expect(keyboard.latched.isEmpty)
    }
}
