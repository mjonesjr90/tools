import CoreGraphics
import Foundation
import RDProtocol
import Testing
@testable import RDInput

/// Three-finger swipes on the trackpad (docs/M5-DESIGN.md §3.2), from scripted touches.
@Suite struct ThreeFingerSwipeTests {
    static var flat: TrackpadConfiguration { TrackpadInterpreterTests.flat }

    /// Three fingers 40 pt apart with the first at (`x`, `y`).
    private static func fingers(_ x: CGFloat, _ y: CGFloat, at time: TimeInterval) -> [TouchSample] {
        [touch(1, x, y, at: time), touch(2, x + 40, y, at: time), touch(3, x + 80, y, at: time)]
    }

    /// Lands three fingers at once, moves them by (`dx`, `dy`) in `steps`, lifts them. Everything sent.
    private static func swipe(
        _ pad: inout TrackpadInterpreter, dx: CGFloat, dy: CGFloat, steps: Int = 8, start: TimeInterval = 0
    ) -> [TrackpadOutput] {
        var out = pad.began(fingers(100, 200, at: start))
        var time = start
        for step in 1...steps {
            time += 0.01
            let part = CGFloat(step) / CGFloat(steps)
            out += pad.moved(fingers(100 + dx * part, 200 + dy * part, at: time))
        }
        out += pad.ended(fingers(100 + dx, 200 + dy, at: time + 0.01))
        return out
    }

    @Test(arguments: [
        (CGFloat(0), CGFloat(-80), KeyChord.missionControl),
        (0, 80, .appWindows),
        (-80, 0, .spaceRight),
        (80, 0, .spaceLeft),
        // The larger axis decides.
        (-70, 30, .spaceRight),
        (25, -60, .missionControl),
    ])
    func eachDirectionSendsItsChordOnce(dx: CGFloat, dy: CGFloat, chord: KeyChord) {
        var pad = TrackpadInterpreter(configuration: Self.flat)
        let out = Self.swipe(&pad, dx: dx, dy: dy)
        #expect(out.inputs == chord.events)
        #expect(out.haptics.isEmpty)
        #expect(!pad.needsTicks && !pad.isDragging)
    }

    @Test func theChordIsControlAndAnArrow() {
        var pad = TrackpadInterpreter(configuration: Self.flat)
        #expect(
            Self.swipe(&pad, dx: 0, dy: -80).inputs
                == [.key(.control, .down), .key(.upArrow, .down), .key(.upArrow, .up), .key(.control, .up)])
    }

    @Test func theChordGoesOutAtTheSwipeDistanceAndOnlyOnce() {
        var pad = TrackpadInterpreter(configuration: Self.flat)
        #expect(pad.began(Self.fingers(100, 200, at: 0)).isEmpty)
        #expect(pad.moved(Self.fingers(100, 165, at: 0.02)).isEmpty)
        #expect(pad.moved(Self.fingers(100, 160, at: 0.03)).inputs == KeyChord.missionControl.events)
        // On and back again: nothing more in this gesture.
        #expect(pad.moved(Self.fingers(100, 60, at: 0.05)).isEmpty)
        #expect(pad.moved(Self.fingers(100, 300, at: 0.08)).isEmpty)
        #expect(pad.ended(Self.fingers(100, 300, at: 0.1)).isEmpty)
        // The next gesture swipes again.
        #expect(Self.swipe(&pad, dx: 80, dy: 0, start: 1).inputs == KeyChord.spaceLeft.events)
    }

    @Test func fingersMayLandOneByOne() {
        var pad = TrackpadInterpreter(configuration: Self.flat)
        #expect(pad.began([touch(1, 100, 200, at: 0)]).isEmpty)
        #expect(pad.began([touch(2, 140, 200, at: 0.03)]).isEmpty)
        #expect(pad.began([touch(3, 180, 200, at: 0.06)]).isEmpty)
        var out: [TrackpadOutput] = []
        for step in 1...6 {
            let x = CGFloat(step) * -10
            out += pad.moved([
                touch(1, 100 + x, 200, at: 0.06 + Double(step) / 100), touch(2, 140 + x, 200, at: 0.06 + Double(step) / 100),
                touch(3, 180 + x, 200, at: 0.06 + Double(step) / 100),
            ])
        }
        // Lifting one by one does nothing more, and is not a click.
        out += pad.ended([touch(3, 120, 200, at: 0.2)])
        out += pad.ended([touch(1, 40, 200, at: 0.21)])
        out += pad.ended([touch(2, 80, 200, at: 0.22)])
        #expect(out.inputs == KeyChord.spaceRight.events)
        #expect(!pad.needsTicks)
    }

    @Test func aPointerMoveThatBeganFirstJustStops() {
        var pad = TrackpadInterpreter(configuration: Self.flat)
        _ = pad.began([touch(1, 100, 200, at: 0)])
        _ = pad.moved([touch(1, 100, 195, at: 0.02)])
        #expect(pad.moved([touch(1, 100, 190, at: 0.04)]).inputs == [.moveRelative(dx: 0, dy: -5)])
        #expect(pad.began([touch(2, 140, 190, at: 0.05), touch(3, 180, 190, at: 0.05)]).isEmpty)
        let out = pad.moved([touch(1, 100, 140, at: 0.1), touch(2, 140, 140, at: 0.1), touch(3, 180, 140, at: 0.1)])
        #expect(out.inputs == KeyChord.missionControl.events)
    }

    @Test func aScrollThatBeganFirstIsCancelledWithoutMomentum() {
        var pad = TrackpadInterpreter(configuration: Self.flat)
        _ = pad.began([touch(1, 100, 200, at: 0), touch(2, 140, 200, at: 0)])
        var before = pad.moved([touch(1, 100, 190, at: 0.02), touch(2, 140, 190, at: 0.02)]).inputs
        before += pad.moved([touch(1, 100, 170, at: 0.04), touch(2, 140, 170, at: 0.04)]).inputs
        #expect(before.scrollPhases == [.began, .changed])
        let landing = pad.began([touch(3, 180, 170, at: 0.06)]).inputs
        #expect(landing.scrollPhases == [.cancelled])
        #expect(landing.momentumPhases.isEmpty)
        #expect(!pad.needsTicks)
        let out = pad.moved([touch(1, 100, 120, at: 0.1), touch(2, 140, 120, at: 0.1), touch(3, 180, 120, at: 0.1)])
        #expect(out.inputs == KeyChord.missionControl.events)
    }

    @Test func aPinchThatBeganFirstEnds() {
        var configuration = Self.flat
        configuration.pinchEnabled = true
        var pad = TrackpadInterpreter(configuration: configuration)
        _ = pad.began([touch(1, 100, 200, at: 0), touch(2, 200, 200, at: 0)])
        _ = pad.moved([touch(1, 80, 200, at: 0.02), touch(2, 220, 200, at: 0.02)])
        #expect(pad.isPinching)
        let landing = pad.began([touch(3, 150, 260, at: 0.05)])
        #expect(landing == [.pinchEnded])
        #expect(!pad.isPinching)
    }

    @Test func tooShortSendsNothingAndIsNotAClick() {
        var pad = TrackpadInterpreter(configuration: Self.flat)
        #expect(Self.swipe(&pad, dx: 0, dy: -30).isEmpty)
        // Three fingers tapping: nothing either.
        #expect(pad.began(Self.fingers(100, 200, at: 1)).isEmpty)
        #expect(pad.ended(Self.fingers(100, 200, at: 1.05)).isEmpty)
        // And the next single tap is a plain click, not a drag.
        _ = pad.began([touch(50, 50, at: 1.1)])
        #expect(pad.ended([touch(50, 50, at: 1.15)]).inputs == leftClick)
        #expect(!pad.isDragging)
    }

    @Test func aLateThirdFingerIsARestingHand() {
        var pad = TrackpadInterpreter(configuration: Self.flat)
        _ = pad.began([touch(1, 100, 200, at: 0), touch(2, 140, 200, at: 0)])
        #expect(pad.began([touch(3, 180, 200, at: 0.31)]).isEmpty)
        #expect(pad.moved(Self.fingers(100, 100, at: 0.4)).isEmpty)
        #expect(pad.ended(Self.fingers(100, 100, at: 0.5)).isEmpty)
        // Just inside the window still counts.
        _ = pad.began([touch(1, 100, 200, at: 1), touch(2, 140, 200, at: 1)])
        _ = pad.began([touch(3, 180, 200, at: 1.29)])
        #expect(pad.moved(Self.fingers(100, 100, at: 1.4)).inputs == KeyChord.missionControl.events)
    }

    @Test func aFourthFingerCallsItOff() {
        var pad = TrackpadInterpreter(configuration: Self.flat)
        _ = pad.began(Self.fingers(100, 200, at: 0))
        _ = pad.moved(Self.fingers(100, 180, at: 0.02))
        #expect(pad.began([touch(4, 220, 180, at: 0.03)]).isEmpty)
        #expect(pad.moved(Self.fingers(100, 80, at: 0.06)).isEmpty)
        #expect(pad.ended(Self.fingers(100, 80, at: 0.1) + [touch(4, 220, 80, at: 0.1)]).isEmpty)
        // Four at once, too.
        _ = pad.began(Self.fingers(100, 200, at: 1) + [touch(4, 220, 200, at: 1)])
        #expect(pad.moved(Self.fingers(100, 80, at: 1.05) + [touch(4, 220, 80, at: 1.05)]).isEmpty)
    }

    @Test func aLiftBeforeTheDistanceCallsItOff() {
        var pad = TrackpadInterpreter(configuration: Self.flat)
        _ = pad.began(Self.fingers(100, 200, at: 0))
        _ = pad.moved(Self.fingers(100, 180, at: 0.02))
        #expect(pad.ended([touch(3, 180, 180, at: 0.03)]).isEmpty)
        // The two that stay do not scroll, move the pointer or swipe.
        #expect(pad.moved([touch(1, 100, 80, at: 0.06), touch(2, 140, 80, at: 0.06)]).isEmpty)
        #expect(pad.ended([touch(1, 100, 80, at: 0.1), touch(2, 140, 80, at: 0.1)]).isEmpty)
    }

    @Test func aDragKeepsItsButton() {
        var pad = TrackpadInterpreter(configuration: Self.flat)
        _ = pad.began([touch(1, 100, 200, at: 0)])
        #expect(pad.tick(time: 0.41).inputs == [.button(.left, down: true, clickCount: 1)])
        // Two more fingers on a held drag end it, as before M5; they are not a swipe.
        var configuration = Self.flat
        configuration.swipeLandingWindow = 5
        pad.configuration = configuration
        let landing = pad.began([touch(2, 140, 200, at: 0.5), touch(3, 180, 200, at: 0.5)])
        #expect(landing.inputs == [.button(.left, down: false, clickCount: 1)])
        #expect(pad.moved(Self.fingers(100, 100, at: 0.6)).isEmpty)
    }

    @Test func offIsTheBehaviourBeforeM5() {
        var configuration = Self.flat
        configuration.threeFingerSwipes = .off
        var pad = TrackpadInterpreter(configuration: configuration)
        #expect(Self.swipe(&pad, dx: 0, dy: -80).isEmpty)
        // A scroll in progress ends normally when the third finger lands.
        _ = pad.began([touch(1, 100, 200, at: 1), touch(2, 140, 200, at: 1)])
        _ = pad.moved([touch(1, 100, 180, at: 1.02), touch(2, 140, 180, at: 1.02)])
        #expect(pad.began([touch(3, 180, 180, at: 1.04)]).inputs.scrollPhases == [.ended])
    }

    @Test func oneDirectionCanBeSwitchedOffOrRemapped() {
        var configuration = Self.flat
        configuration.threeFingerSwipes.down = nil
        configuration.threeFingerSwipes.up = .appSwitcher
        configuration.swipeDistance = 20
        var pad = TrackpadInterpreter(configuration: configuration)
        #expect(Self.swipe(&pad, dx: 0, dy: 80).isEmpty)
        #expect(Self.swipe(&pad, dx: 0, dy: -25, start: 1).inputs == KeyChord.appSwitcher.events)
    }

    @Test func aCancelMidSwipeForgetsIt() {
        var pad = TrackpadInterpreter(configuration: Self.flat)
        _ = pad.began(Self.fingers(100, 200, at: 0))
        _ = pad.moved(Self.fingers(100, 180, at: 0.02))
        #expect(pad.cancelled(time: 0.03).isEmpty)
        #expect(pad.moved(Self.fingers(100, 80, at: 0.05)).isEmpty)
        // A fresh one-finger touch works as ever.
        _ = pad.began([touch(50, 50, at: 1)])
        #expect(pad.ended([touch(50, 50, at: 1.05)]).inputs == leftClick)
    }
}
