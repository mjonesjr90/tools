import CoreGraphics
import Foundation
import RDProtocol
import Testing
@testable import RDInput

@Suite struct InputInjectorTests {
    static let layout = DisplayLayout(displays: [
        DisplayInfo(id: 1, bounds: CGRect(x: 0, y: 0, width: 1000, height: 800)),
        DisplayInfo(id: 2, bounds: CGRect(x: 1000, y: 0, width: 1000, height: 800)),
    ])

    private func context(cursor: CGPoint? = nil, time: TimeInterval = 0, epoch: UInt8? = 0, display: UInt32? = 1) -> InjectionContext {
        InjectionContext(layout: Self.layout, streamedDisplay: display, epoch: epoch, cursor: cursor, time: time)
    }

    private func mouse(
        _ kind: MouseEventKind, _ x: CGFloat, _ y: CGFloat, button: MouseButton = .left, clicks: Int = 0, dx: Int = 0,
        dy: Int = 0, flags: ModifierFlags = []
    ) -> InjectedEvent {
        .mouse(kind, at: CGPoint(x: x, y: y), button: button, clickCount: clicks, deltaX: dx, deltaY: dy, flags: flags)
    }

    @Test func relativeMovesIntegrateFromTheRealCursor() {
        var injector = InputInjector()
        #expect(injector.wantsCursor(at: 0))
        #expect(
            injector.handle(.moveRelative(dx: 10, dy: -5), context: context(cursor: CGPoint(x: 100, y: 100)))
                == [mouse(.moved, 110, 95, dx: 10, dy: -5)])
        // Within 100 ms the injector trusts its own position, even if the Mac's value lags.
        #expect(!injector.wantsCursor(at: 0.01))
        #expect(
            injector.handle(.moveRelative(dx: 10, dy: 0), context: context(cursor: CGPoint(x: 100, y: 100), time: 0.01))
                == [mouse(.moved, 120, 95, dx: 10)])
        #expect(injector.cursor == CGPoint(x: 120, y: 95))
    }

    @Test func cursorIsReadAgainAfterAnIdleGap() {
        var injector = InputInjector()
        _ = injector.handle(.moveRelative(dx: 10, dy: 0), context: context(cursor: CGPoint(x: 100, y: 100)))
        #expect(!injector.wantsCursor(at: 0.09))
        #expect(injector.wantsCursor(at: 0.11))
        // Someone moved the real mouse meanwhile.
        #expect(
            injector.handle(.moveRelative(dx: 1, dy: 1), context: context(cursor: CGPoint(x: 500, y: 500), time: 0.2))
                == [mouse(.moved, 501, 501, dx: 1, dy: 1)])
        // No reading available: carry on from our own value.
        #expect(injector.handle(.moveRelative(dx: 1, dy: 0), context: context(time: 5)) == [mouse(.moved, 502, 501, dx: 1)])
    }

    @Test func relativeMovesAreClampedToTheStreamedDisplay() {
        var injector = InputInjector()
        #expect(
            injector.handle(.moveRelative(dx: 500, dy: -500), context: context(cursor: CGPoint(x: 900, y: 100)))
                == [mouse(.moved, 999.5, 0, dx: 500, dy: -500)])
        // With no streamed display the pointer may cross to the neighbour.
        var free = InputInjector()
        #expect(
            free.handle(.moveRelative(dx: 500, dy: 0), context: context(cursor: CGPoint(x: 900, y: 100), display: nil))
                == [mouse(.moved, 1400, 100, dx: 500)])
        // With no cursor reading at all it starts from the middle of the streamed display.
        var blind = InputInjector()
        #expect(blind.handle(.moveRelative(dx: 1, dy: 0), context: context(display: 2)) == [mouse(.moved, 1501, 400, dx: 1)])
    }

    @Test func fractionalDeltasCarryTheirRemainder() {
        var injector = InputInjector()
        var total = 0
        var events: [InjectedEvent] = []
        for step in 0..<10 {
            events += injector.handle(
                .moveRelative(dx: 0.4, dy: 0), context: context(cursor: CGPoint(x: 100, y: 100), time: Double(step) * 0.01))
        }
        for case .mouse(_, _, _, _, let deltaX, _, _) in events { total += deltaX }
        #expect(total == 4)
        // The position itself stays fractional.
        #expect(abs((injector.cursor?.x ?? 0) - 104) < 0.001)
    }

    @Test func absoluteMovesMapOntoTheStreamedDisplay() {
        var injector = InputInjector()
        #expect(
            injector.handle(.moveAbsolute(epoch: 0, x: 0, y: 65535), context: context(cursor: CGPoint(x: 10, y: 20), display: 2))
                == [mouse(.moved, 1000, 799.5, dx: 990, dy: 780)])
        // A touch from before a display switch must not land on the new display.
        #expect(injector.handle(.moveAbsolute(epoch: 3, x: 5, y: 5), context: context(time: 1, epoch: 4)).isEmpty)
        // No video yet: nowhere to map to.
        #expect(injector.handle(.moveAbsolute(epoch: 0, x: 5, y: 5), context: context(time: 1, display: nil)).isEmpty)
        #expect(injector.handle(.moveAbsolute(epoch: 0, x: 5, y: 5), context: context(time: 1, display: 77)).isEmpty)
        // An unknown epoch on the agent (nil) lets everything through.
        #expect(injector.handle(.moveAbsolute(epoch: 9, x: 0, y: 0), context: context(time: 1, epoch: nil)).count == 1)
    }

    @Test func aHeldButtonTurnsMovesIntoDrags() {
        var injector = InputInjector()
        let start = context(cursor: CGPoint(x: 100, y: 100))
        #expect(injector.handle(.button(.left, down: true, clickCount: 1), context: start) == [mouse(.down, 100, 100, clicks: 1)])
        #expect(injector.hasHeldInput)
        #expect(
            injector.handle(.moveRelative(dx: 5, dy: 5), context: context(time: 0.01)) == [mouse(.dragged, 105, 105, clicks: 1, dx: 5, dy: 5)])
        #expect(
            injector.handle(.moveAbsolute(epoch: 0, x: 0, y: 0), context: context(time: 0.02))
                == [mouse(.dragged, 0, 0, clicks: 1, dx: -105, dy: -105)])
        #expect(injector.handle(.button(.left, down: false, clickCount: 1), context: context(time: 0.03)) == [mouse(.up, 0, 0, clicks: 1)])
        #expect(!injector.hasHeldInput)
        #expect(injector.handle(.moveRelative(dx: 5, dy: 5), context: context(time: 0.04)) == [mouse(.moved, 5, 5, dx: 5, dy: 5)])

        // Right and other buttons drag as themselves.
        _ = injector.handle(.button(.right, down: true, clickCount: 1), context: context(time: 0.05))
        #expect(
            injector.handle(.moveRelative(dx: 1, dy: 0), context: context(time: 0.06))
                == [mouse(.dragged, 6, 5, button: .right, clicks: 1, dx: 1)])
    }

    @Test func clickCountPassesThrough() {
        var injector = InputInjector()
        let at = context(cursor: CGPoint(x: 50, y: 60))
        #expect(injector.handle(.button(.left, down: true, clickCount: 2), context: at) == [mouse(.down, 50, 60, clicks: 2)])
        #expect(injector.handle(.button(.left, down: false, clickCount: 2), context: at) == [mouse(.up, 50, 60, clicks: 2)])
        #expect(injector.handle(.button(.left, down: true, clickCount: 3), context: at) == [mouse(.down, 50, 60, clicks: 3)])
        _ = injector.handle(.button(.left, down: false, clickCount: 3), context: at)
        // A zero count from a careless client still makes a valid click.
        #expect(injector.handle(.button(.middle, down: true, clickCount: 0), context: at) == [mouse(.down, 50, 60, button: .middle, clicks: 1)])
    }

    @Test func duplicateDownAndStrayUpAreDropped() {
        var injector = InputInjector()
        let at = context(cursor: CGPoint(x: 50, y: 60))
        #expect(injector.handle(.button(.left, down: false, clickCount: 1), context: at).isEmpty)
        _ = injector.handle(.button(.left, down: true, clickCount: 1), context: at)
        #expect(injector.handle(.button(.left, down: true, clickCount: 1), context: at).isEmpty)
        #expect(injector.handle(.button(.right, down: false, clickCount: 1), context: at).isEmpty)
        #expect(injector.heldButtons == [.left])

        #expect(injector.handle(.key(.ansiA, .up), context: at).isEmpty)
        #expect(injector.handle(.key(.ansiA, .repeat), context: at).isEmpty)
        #expect(injector.handle(.key(.ansiA, .down), context: at) == [.key(.ansiA, down: true, isRepeat: false, flags: [])])
        // A second down for a held key is a repeat.
        #expect(injector.handle(.key(.ansiA, .down), context: at) == [.key(.ansiA, down: true, isRepeat: true, flags: [])])
        #expect(injector.handle(.key(.ansiA, .repeat), context: at) == [.key(.ansiA, down: true, isRepeat: true, flags: [])])
        #expect(injector.handle(.key(.ansiA, .up), context: at) == [.key(.ansiA, down: false, isRepeat: false, flags: [])])
        #expect(injector.handle(.key(.ansiA, .up), context: at).isEmpty)
    }

    @Test func heldModifiersStampEveryEvent() {
        var injector = InputInjector()
        let at = context(cursor: CGPoint(x: 50, y: 60))
        // The modifier's own event already carries its flag.
        #expect(injector.handle(.key(.command, .down), context: at) == [.key(.command, down: true, isRepeat: false, flags: .command)])
        #expect(
            injector.handle(.key(.rightShift, .down), context: at)
                == [.key(.rightShift, down: true, isRepeat: false, flags: [.command, .shift])])
        let both: ModifierFlags = [.command, .shift]
        #expect(injector.flags == both)
        #expect(injector.handle(.key(.ansiZ, .down), context: at) == [.key(.ansiZ, down: true, isRepeat: false, flags: both)])
        #expect(injector.handle(.button(.left, down: true, clickCount: 1), context: at) == [mouse(.down, 50, 60, clicks: 1, flags: both)])
        #expect(
            injector.handle(.moveRelative(dx: 1, dy: 0), context: at) == [mouse(.dragged, 51, 60, clicks: 1, dx: 1, flags: both)])
        #expect(
            injector.handle(.scroll(dx: 1, dy: 2, phase: .changed, momentum: .none, lineUnits: false), context: at)
                == [.scroll(dx: 1, dy: 2, phase: .changed, momentum: .none, lineUnits: false, flags: both)])
        // Releasing a modifier: its event shows the flag gone.
        #expect(injector.handle(.key(.command, .up), context: at) == [.key(.command, down: false, isRepeat: false, flags: .shift)])
        // Arrows and keypad keys add their own flags.
        #expect(
            injector.handle(.key(.leftArrow, .down), context: at)
                == [.key(.leftArrow, down: true, isRepeat: false, flags: [.shift, .numericPad, .function])])
        #expect(
            injector.handle(.key(.ansiKeypad5, .down), context: at)
                == [.key(.ansiKeypad5, down: true, isRepeat: false, flags: [.shift, .numericPad])])
        #expect(injector.handle(.key(.f5, .down), context: at) == [.key(.f5, down: true, isRepeat: false, flags: [.shift, .function])])
    }

    @Test func capsLockToggles() {
        var injector = InputInjector()
        let at = context()
        #expect(injector.handle(.key(.capsLock, .down), context: at) == [.key(.capsLock, down: true, isRepeat: false, flags: .capsLock)])
        _ = injector.handle(.key(.capsLock, .up), context: at)
        #expect(injector.handle(.key(.ansiA, .down), context: at) == [.key(.ansiA, down: true, isRepeat: false, flags: .capsLock)])
        _ = injector.handle(.key(.capsLock, .down), context: at)
        _ = injector.handle(.key(.capsLock, .up), context: at)
        #expect(injector.flags == [])
    }

    @Test func textPassesThrough() {
        var injector = InputInjector()
        #expect(injector.handle(.text("héllo"), context: context()) == [.text("héllo")])
        #expect(injector.handle(.text(""), context: context()).isEmpty)
    }

    @Test func releaseAllReleasesKeysThenButtonsThenModifiersOnce() {
        var injector = InputInjector()
        let at = context(cursor: CGPoint(x: 50, y: 60))
        for event: InputEvent in [
            .key(.command, .down), .key(.ansiA, .down), .key(.shift, .down), .key(.ansiB, .down),
            .button(.left, down: true, clickCount: 2),
        ] {
            _ = injector.handle(event, context: at)
        }
        let both: ModifierFlags = [.command, .shift]
        #expect(
            injector.handle(.releaseAll, context: at) == [
                .key(.ansiA, down: false, isRepeat: false, flags: both),
                .key(.ansiB, down: false, isRepeat: false, flags: both),
                mouse(.up, 50, 60, clicks: 2, flags: both),
                .key(.shift, down: false, isRepeat: false, flags: .command),
                .key(.command, down: false, isRepeat: false, flags: []),
            ])
        #expect(!injector.hasHeldInput)
        #expect(injector.releaseAll().isEmpty)
        #expect(injector.handle(.releaseAll, context: at).isEmpty)
        // Afterwards moves are plain moves again.
        #expect(injector.handle(.moveRelative(dx: 1, dy: 0), context: at) == [mouse(.moved, 51, 60, dx: 1)])
    }

    @Test func recordingSinkRemembersAndFollowsThePointer() {
        let sink = RecordingInputSink()
        #expect(sink.status.enabled)
        sink.post(mouse(.moved, 10, 20))
        sink.post(.text("x"))
        #expect(sink.events == [mouse(.moved, 10, 20), .text("x")])
        #expect(sink.cursorLocation() == CGPoint(x: 10, y: 20))
        sink.followsMoves = false
        sink.post(mouse(.moved, 30, 40))
        #expect(sink.cursorLocation() == CGPoint(x: 10, y: 20))
        sink.removeAll()
        #expect(sink.events.isEmpty)
        sink.status = InputStatus(enabled: false, reason: .disabled)
        #expect(sink.status.reason == .disabled)
        #expect(sink.displayLayout().displays.count == 1)
    }
}
