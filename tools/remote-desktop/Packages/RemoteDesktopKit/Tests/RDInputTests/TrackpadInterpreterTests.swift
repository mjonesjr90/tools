import CoreGraphics
import Foundation
import RDProtocol
import Testing
@testable import RDInput

@Suite struct TrackpadInterpreterTests {
    /// Gain 1 at every speed, so distances in the tests are plain.
    static var flat: TrackpadConfiguration {
        var configuration = TrackpadConfiguration()
        configuration.acceleration = PointerAcceleration(baseGain: 1, slope: 0)
        return configuration
    }

    @Test func nothingMovesInsideTheSlop() {
        var pad = TrackpadInterpreter(configuration: Self.flat)
        #expect(pad.began([touch(100, 100, at: 0)]).isEmpty)
        #expect(pad.moved([touch(102, 101, at: 0.01)]).isEmpty)
        // Crossing the slop starts motion from here; nothing jumps.
        #expect(pad.moved([touch(104, 100, at: 0.02)]).isEmpty)
        #expect(pad.moved([touch(109, 103, at: 0.03)]).inputs == [.moveRelative(dx: 5, dy: 3)])
        #expect(pad.moved([touch(109, 103, at: 0.04)]).isEmpty)
        // Lifting after a move is not a click.
        #expect(pad.ended([touch(109, 103, at: 0.05)]).isEmpty)
        #expect(!pad.needsTicks)
    }

    @Test func accelerationScalesFastMoves() {
        var pad = TrackpadInterpreter()
        _ = pad.began([touch(0, 0, at: 0)])
        _ = pad.moved([touch(10, 0, at: 0.01)])
        var slow: [InputEvent] = []
        // 60 pt/s: under 1:1.
        for step in 1...20 { slow += pad.moved([touch(10 + CGFloat(step), 0, at: 0.01 + Double(step) / 60)]).inputs }
        #expect(slow.relativeTravel.dx < 20 && slow.relativeTravel.dx > 10)
        _ = pad.ended([touch(30, 0, at: 1)])

        _ = pad.began([touch(0, 0, at: 2)])
        _ = pad.moved([touch(10, 0, at: 2.01)])
        var fast: [InputEvent] = []
        // 1800 pt/s: well over 1:1.
        for step in 1...10 { fast += pad.moved([touch(10 + CGFloat(step) * 30, 0, at: 2.01 + Double(step) / 60)]).inputs }
        #expect(fast.relativeTravel.dx > 600)
        #expect(fast.relativeTravel.dy == 0)
    }

    @Test func tapClicksAtLiftWithNoDelay() {
        var pad = TrackpadInterpreter(configuration: Self.flat)
        _ = pad.began([touch(50, 50, at: 0)])
        let out = pad.ended([touch(51, 50, at: 0.1)])
        #expect(out.inputs == leftClick)
        #expect(out.haptics == [.click])
        #expect(!pad.needsTicks)
    }

    @Test func slowOrWanderingTouchIsNotATap() {
        var pad = TrackpadInterpreter(configuration: Self.flat)
        _ = pad.began([touch(50, 50, at: 0)])
        #expect(pad.ended([touch(50, 50, at: 0.3)]).isEmpty)

        _ = pad.began([touch(50, 50, at: 1)])
        _ = pad.moved([touch(58, 50, at: 1.05)])
        #expect(pad.ended([touch(58, 50, at: 1.1)]).isEmpty)
    }

    @Test func doubleTapIsADoubleClick() {
        var pad = TrackpadInterpreter(configuration: Self.flat)
        _ = pad.began([touch(50, 50, at: 0)])
        #expect(pad.ended([touch(50, 50, at: 0.08)]).inputs == leftClick)
        _ = pad.began([touch(52, 51, at: 0.2)])
        #expect(pad.needsTicks)
        #expect(pad.tick(time: 0.25).isEmpty)
        #expect(
            pad.ended([touch(52, 51, at: 0.28)]).inputs
                == [.button(.left, down: true, clickCount: 2), .button(.left, down: false, clickCount: 2)])
        // A third quick tap is a triple click; a late one starts over.
        _ = pad.began([touch(50, 50, at: 0.4)])
        #expect(pad.ended([touch(50, 50, at: 0.45)]).inputs.first == .button(.left, down: true, clickCount: 3))
        _ = pad.began([touch(50, 50, at: 2)])
        #expect(pad.ended([touch(50, 50, at: 2.05)]).inputs == leftClick)
    }

    @Test func tapAndAHalfDragsAndReleasesAfterTheLiftGrace() {
        var pad = TrackpadInterpreter(configuration: Self.flat)
        _ = pad.began([touch(50, 50, at: 0)])
        #expect(pad.ended([touch(50, 50, at: 0.05)]).inputs == leftClick)

        _ = pad.began([touch(50, 50, at: 0.15)])
        // Within the tap slop nothing happens yet: it could still be a double tap.
        #expect(pad.moved([touch(54, 50, at: 0.17)]).isEmpty)
        let start = pad.moved([touch(60, 50, at: 0.19)])
        #expect(start.inputs == [.button(.left, down: true, clickCount: 1)])
        #expect(start.haptics == [.dragStart])
        #expect(pad.isDragging)
        #expect(pad.moved([touch(70, 55, at: 0.21)]).inputs == [.moveRelative(dx: 10, dy: 5)])

        // Lifting does not release yet…
        #expect(pad.ended([touch(70, 55, at: 0.3)]).isEmpty)
        #expect(pad.needsTicks)
        #expect(pad.tick(time: 0.5).isEmpty)
        // …so the finger can come back and carry on.
        #expect(pad.began([touch(20, 20, at: 0.55)]).isEmpty)
        #expect(pad.tick(time: 0.7).isEmpty)
        _ = pad.moved([touch(24, 20, at: 0.71)])
        #expect(pad.moved([touch(30, 20, at: 0.72)]).inputs == [.moveRelative(dx: 6, dy: 0)])
        #expect(pad.ended([touch(30, 20, at: 0.8)]).isEmpty)
        #expect(pad.tick(time: 1.0).isEmpty)
        let release = pad.tick(time: 1.11)
        #expect(release.inputs == [.button(.left, down: false, clickCount: 1)])
        #expect(!pad.isDragging && !pad.needsTicks)
    }

    @Test func tapThenStayingDownStartsADragWithoutMoving() {
        var pad = TrackpadInterpreter(configuration: Self.flat)
        _ = pad.began([touch(50, 50, at: 0)])
        _ = pad.ended([touch(50, 50, at: 0.05)])
        _ = pad.began([touch(50, 50, at: 0.1)])
        #expect(pad.tick(time: 0.3).isEmpty)
        #expect(pad.tick(time: 0.36).inputs == [.button(.left, down: true, clickCount: 1)])
        _ = pad.moved([touch(54, 50, at: 0.4)])
        #expect(pad.moved([touch(58, 50, at: 0.42)]).inputs == [.moveRelative(dx: 4, dy: 0)])
    }

    @Test func holdStillThenMoveDragsAndReleasesAtLift() {
        var pad = TrackpadInterpreter(configuration: Self.flat)
        _ = pad.began([touch(50, 50, at: 0)])
        #expect(pad.needsTicks)
        #expect(pad.tick(time: 0.39).isEmpty)
        let start = pad.tick(time: 0.41)
        #expect(start.inputs == [.button(.left, down: true, clickCount: 1)])
        #expect(start.haptics == [.dragStart])
        _ = pad.moved([touch(54, 50, at: 0.5)])
        #expect(pad.moved([touch(64, 50, at: 0.52)]).inputs == [.moveRelative(dx: 10, dy: 0)])
        let release = pad.ended([touch(64, 50, at: 0.6)])
        #expect(release.inputs == [.button(.left, down: false, clickCount: 1)])
        #expect(!pad.needsTicks)
    }

    @Test func movingBeforeTheHoldDelayIsAPlainMove() {
        var pad = TrackpadInterpreter(configuration: Self.flat)
        _ = pad.began([touch(50, 50, at: 0)])
        _ = pad.moved([touch(55, 50, at: 0.1)])
        #expect(!pad.needsTicks)
        #expect(pad.tick(time: 0.5).isEmpty)
        #expect(pad.moved([touch(60, 50, at: 0.6)]).inputs == [.moveRelative(dx: 5, dy: 0)])
    }

    @Test func dragsCanBeSwitchedOff() {
        var configuration = Self.flat
        configuration.holdToDragEnabled = false
        configuration.tapAndAHalfEnabled = false
        var pad = TrackpadInterpreter(configuration: configuration)
        _ = pad.began([touch(50, 50, at: 0)])
        #expect(!pad.needsTicks)
        _ = pad.ended([touch(50, 50, at: 0.05)])
        _ = pad.began([touch(50, 50, at: 0.1)])
        #expect(!pad.needsTicks)
        _ = pad.moved([touch(54, 50, at: 0.12)])
        #expect(pad.moved([touch(60, 50, at: 0.14)]).inputs == [.moveRelative(dx: 6, dy: 0)])
    }

    @Test func twoFingerTapIsARightClick() {
        var pad = TrackpadInterpreter(configuration: Self.flat)
        _ = pad.began([touch(1, 50, 50, at: 0)])
        _ = pad.began([touch(2, 90, 50, at: 0.02)])
        #expect(pad.ended([touch(1, 50, 50, at: 0.1)]).isEmpty)
        let out = pad.ended([touch(2, 90, 50, at: 0.12)])
        #expect(out.inputs == rightClick)
        #expect(out.haptics == [.click])

        // Both at once, lifted together.
        _ = pad.began([touch(1, 50, 50, at: 1), touch(2, 90, 50, at: 1)])
        #expect(pad.ended([touch(1, 50, 50, at: 1.1), touch(2, 90, 50, at: 1.1)]).inputs == rightClick)
        // Too slow: nothing.
        _ = pad.began([touch(1, 50, 50, at: 2), touch(2, 90, 50, at: 2)])
        #expect(pad.ended([touch(1, 50, 50, at: 2.4), touch(2, 90, 50, at: 2.4)]).isEmpty)
    }

    @Test func twoFingerPanScrollsWithPhasesAndNaturalDirection() {
        var pad = TrackpadInterpreter(configuration: Self.flat)
        _ = pad.began([touch(1, 50, 50, at: 0), touch(2, 90, 50, at: 0)])
        var events: [InputEvent] = []
        // Both fingers move down 2 pt per frame, slowly enough not to coast afterwards.
        for step in 1...10 {
            let y = 50 + CGFloat(step) * 2
            let time = Double(step) * 0.05
            events += pad.moved([touch(1, 50, y, at: time), touch(2, 90, y, at: time)]).inputs
        }
        events += pad.ended([touch(1, 50, 70, at: 0.9), touch(2, 90, 70, at: 0.9)]).inputs
        #expect(events.scrollPhases.first == .began)
        #expect(events.scrollPhases.last == .ended)
        #expect(events.scrollPhases.dropFirst().dropLast().allSatisfy { $0 == .changed })
        #expect(events.momentumPhases.isEmpty)
        // Fingers went down, so content goes down: a positive (scroll-up) delta. The first 4 pt were slop.
        #expect(events.scrollTravel.dy == 16)
        #expect(events.scrollTravel.dx == 0)
        #expect(!pad.needsTicks)

        var configuration = Self.flat
        configuration.naturalScrolling = false
        configuration.scrollScale = 2
        var classic = TrackpadInterpreter(configuration: configuration)
        _ = classic.began([touch(1, 50, 50, at: 0), touch(2, 90, 50, at: 0)])
        _ = classic.moved([touch(1, 50, 54, at: 0.1), touch(2, 90, 54, at: 0.1)])
        #expect(classic.moved([touch(1, 50, 59, at: 0.2), touch(2, 90, 59, at: 0.2)]).inputs.scrollTravel.dy == -10)
    }

    private func flick(_ pad: inout TrackpadInterpreter) -> [InputEvent] {
        var events = pad.began([touch(1, 50, 50, at: 0), touch(2, 90, 50, at: 0)]).inputs
        // 20 pt per 1/60 s = 1200 pt/s.
        for step in 1...8 {
            let y = 50 + CGFloat(step) * 20
            let time = Double(step) / 60
            events += pad.moved([touch(1, 50, y, at: time), touch(2, 90, y, at: time)]).inputs
        }
        events += pad.ended([touch(1, 50, 210, at: 8.0 / 60), touch(2, 90, 210, at: 8.0 / 60)]).inputs
        return events
    }

    @Test func flickCoastsAndStopsByItself() {
        var pad = TrackpadInterpreter(configuration: Self.flat)
        var events = flick(&pad)
        #expect(events.scrollPhases.last == .ended)
        #expect(events.momentumPhases == [.begin])
        #expect(pad.needsTicks)
        var time = 8.0 / 60
        var steps: [Float] = []
        while pad.needsTicks, time < 10 {
            time += 1.0 / 60
            let out = pad.tick(time: time).inputs
            events += out
            if case .scroll(_, let dy, _, .continue, _)? = out.first { steps.append(dy) }
        }
        #expect(time < 5)
        #expect(events.momentumPhases.first == .begin && events.momentumPhases.last == .end)
        #expect(events.momentumPhases.filter { $0 == .end }.count == 1)
        // Same direction as the pan, and decaying.
        #expect(steps.count > 10)
        #expect(steps.allSatisfy { $0 > 0 })
        #expect(zip(steps, steps.dropFirst()).allSatisfy { $0 > $1 })
        #expect(pad.tick(time: time + 1).isEmpty)
    }

    @Test func aTouchStopsTheCoasting() {
        var pad = TrackpadInterpreter(configuration: Self.flat)
        _ = flick(&pad)
        #expect(!pad.tick(time: 0.2).isEmpty)
        let out = pad.began([touch(3, 10, 10, at: 0.25)])
        #expect(out.inputs == [.scroll(dx: 0, dy: 0, phase: .none, momentum: .end, lineUnits: false)])
        #expect(pad.tick(time: 0.3).inputs.momentumPhases.isEmpty)
    }

    @Test func momentumCanBeSwitchedOff() {
        var configuration = Self.flat
        configuration.momentumEnabled = false
        var pad = TrackpadInterpreter(configuration: configuration)
        #expect(flick(&pad).momentumPhases.isEmpty)
        #expect(!pad.needsTicks)
    }

    @Test func cancelReleasesTheButtonAndEndsTheScroll() {
        var pad = TrackpadInterpreter(configuration: Self.flat)
        _ = pad.began([touch(50, 50, at: 0)])
        _ = pad.tick(time: 0.5)
        #expect(pad.isDragging)
        #expect(pad.cancelled(time: 0.6).inputs == [.button(.left, down: false, clickCount: 1)])
        #expect(!pad.isDragging && !pad.needsTicks)
        #expect(pad.cancelled(time: 0.7).isEmpty)

        _ = pad.began([touch(1, 50, 50, at: 1), touch(2, 90, 50, at: 1)])
        _ = pad.moved([touch(1, 50, 60, at: 1.01), touch(2, 90, 60, at: 1.01)])
        #expect(pad.cancelled(time: 1.02).inputs.scrollPhases == [.cancelled])
        // A cancelled touch that "ends" later does nothing.
        #expect(pad.ended([touch(1, 50, 60, at: 1.1)]).isEmpty)
    }

    @Test func aSecondFingerEndsADragAndThreeFingersAreIgnored() {
        var pad = TrackpadInterpreter(configuration: Self.flat)
        _ = pad.began([touch(1, 50, 50, at: 0)])
        _ = pad.tick(time: 0.5)
        #expect(pad.began([touch(2, 90, 50, at: 0.6)]).inputs == [.button(.left, down: false, clickCount: 1)])
        // A third finger: reserved, so the gesture goes quiet until every finger is up.
        #expect(pad.began([touch(3, 130, 50, at: 0.7)]).isEmpty)
        #expect(pad.moved([touch(1, 50, 90, at: 0.8), touch(2, 90, 90, at: 0.8), touch(3, 130, 90, at: 0.8)]).isEmpty)
        #expect(pad.ended([touch(1, 50, 90, at: 0.9), touch(2, 90, 90, at: 0.9)]).isEmpty)
        #expect(pad.moved([touch(3, 100, 100, at: 1)]).isEmpty)
        #expect(pad.ended([touch(3, 100, 100, at: 1.1)]).isEmpty)
        // Back to normal.
        _ = pad.began([touch(4, 50, 50, at: 2)])
        #expect(pad.ended([touch(4, 50, 50, at: 2.05)]).inputs == leftClick)
    }
}
