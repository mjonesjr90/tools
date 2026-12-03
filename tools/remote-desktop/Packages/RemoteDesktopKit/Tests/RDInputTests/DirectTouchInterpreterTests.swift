import CoreGraphics
import Foundation
import RDProtocol
import Testing
@testable import RDInput

@Suite struct DirectTouchInterpreterTests {
    /// A 1000×500 picture filling a 1000×500 view... inside a 1000×700 view: bars of 100 pt above and below.
    static let viewport = ViewportMapping(videoSize: CGSize(width: 2000, height: 1000), viewSize: CGSize(width: 1000, height: 700))

    private func make() -> DirectTouchInterpreter {
        DirectTouchInterpreter(viewport: Self.viewport, epoch: 4)
    }

    private func absolute(_ x: CGFloat, _ y: CGFloat) -> InputEvent {
        let position = Self.viewport.normalizedClamped(fromView: CGPoint(x: x, y: y))!
        return .moveAbsolute(epoch: 4, x: position.x, y: position.y)
    }

    @Test func tapMovesThereAndClicks() {
        var direct = make()
        #expect(direct.began([touch(500, 350, at: 0)]).isEmpty)
        let out = direct.ended([touch(502, 351, at: 0.1)])
        #expect(out.inputs == [absolute(500, 350)] + leftClick)
        #expect(out.inputs.first == .moveAbsolute(epoch: 4, x: 32768, y: 32768))
        #expect(out.haptics == [.click])
        #expect(!direct.needsTicks)
    }

    @Test func doubleTapNearbyIsADoubleClick() {
        var direct = make()
        _ = direct.began([touch(500, 350, at: 0)])
        _ = direct.ended([touch(500, 350, at: 0.1)])
        _ = direct.began([touch(510, 355, at: 0.3)])
        #expect(
            direct.ended([touch(510, 355, at: 0.38)]).inputs
                == [absolute(510, 355), .button(.left, down: true, clickCount: 2), .button(.left, down: false, clickCount: 2)])
        // Far away: a fresh single click.
        _ = direct.began([touch(800, 200, at: 0.5)])
        #expect(direct.ended([touch(800, 200, at: 0.55)]).inputs == [absolute(800, 200)] + leftClick)
    }

    @Test func touchesOutsideThePictureAreIgnored() {
        var direct = make()
        #expect(direct.began([touch(500, 50, at: 0)]).isEmpty)
        #expect(!direct.needsTicks)
        #expect(direct.moved([touch(500, 300, at: 0.1)]).isEmpty)
        #expect(direct.ended([touch(500, 300, at: 0.2)]).isEmpty)
        // The next touch is a new gesture.
        _ = direct.began([touch(500, 350, at: 1)])
        #expect(direct.ended([touch(500, 350, at: 1.1)]).inputs.count == 3)
    }

    @Test func oneFingerPanScrollsFromWhereItStarted() {
        var direct = make()
        _ = direct.began([touch(500, 350, at: 0)])
        var events = direct.moved([touch(500, 360, at: 0.05)]).inputs
        #expect(events == [absolute(500, 350), .scroll(dx: 0, dy: 0, phase: .began, momentum: .none, lineUnits: false)])
        events += direct.moved([touch(500, 380, at: 0.15)]).inputs
        events += direct.moved([touch(495, 400, at: 0.25)]).inputs
        events += direct.ended([touch(495, 400, at: 0.6)]).inputs
        #expect(events.scrollPhases == [.began, .changed, .changed, .ended])
        // Content follows the finger: down and a little left.
        #expect(events.scrollTravel.dy == 40)
        #expect(events.scrollTravel.dx == -5)
        #expect(events.momentumPhases.isEmpty)
        #expect(!direct.needsTicks)
    }

    @Test func flickCoastsUntilTouched() {
        var direct = make()
        _ = direct.began([touch(500, 350, at: 0)])
        var events: [InputEvent] = []
        for step in 1...8 {
            events += direct.moved([touch(500, 350 + CGFloat(step) * 15, at: Double(step) / 60)]).inputs
        }
        events += direct.ended([touch(500, 470, at: 8.0 / 60)]).inputs
        #expect(events.momentumPhases == [.begin])
        #expect(direct.needsTicks)
        #expect(direct.tick(time: 0.2).inputs.momentumPhases == [.continue])
        #expect(direct.began([touch(300, 300, at: 0.3)]).inputs.momentumPhases == [.end])
    }

    @Test func longPressThenMoveDrags() {
        var direct = make()
        _ = direct.began([touch(200, 300, at: 0)])
        #expect(direct.needsTicks)
        #expect(direct.tick(time: 0.3).isEmpty)
        #expect(direct.tick(time: 0.41) == [.haptic(.longPress)])
        #expect(!direct.needsTicks)
        let start = direct.moved([touch(210, 300, at: 0.5)])
        #expect(start.inputs == [absolute(200, 300), .button(.left, down: true, clickCount: 1), absolute(210, 300)])
        #expect(direct.isDragging)
        #expect(direct.moved([touch(400, 450, at: 0.6)]).inputs == [absolute(400, 450)])
        // Leaving the picture keeps tracking along its edge.
        #expect(direct.moved([touch(400, 650, at: 0.7)]).inputs == [absolute(400, 600)])
        #expect(direct.ended([touch(400, 650, at: 0.8)]).inputs == [.button(.left, down: false, clickCount: 1)])
        #expect(!direct.isDragging)
    }

    @Test func longPressThenLiftIsARightClick() {
        var direct = make()
        _ = direct.began([touch(200, 300, at: 0)])
        _ = direct.tick(time: 0.45)
        #expect(direct.ended([touch(201, 300, at: 0.6)]).inputs == [absolute(200, 300)] + rightClick)
        // The same without a tick in between (the display link was late).
        _ = direct.began([touch(200, 300, at: 1)])
        #expect(direct.ended([touch(200, 300, at: 1.5)]).inputs == [absolute(200, 300)] + rightClick)
    }

    @Test func twoFingerTapAndPan() {
        var direct = make()
        _ = direct.began([touch(1, 400, 300, at: 0), touch(2, 440, 300, at: 0)])
        #expect(direct.ended([touch(1, 400, 300, at: 0.1), touch(2, 440, 300, at: 0.1)]).inputs == [absolute(420, 300)] + rightClick)

        _ = direct.began([touch(1, 400, 300, at: 1)])
        _ = direct.began([touch(2, 440, 300, at: 1.02)])
        var events = direct.moved([touch(1, 400, 310, at: 1.1), touch(2, 440, 310, at: 1.1)]).inputs
        #expect(events.first == absolute(420, 300))
        events += direct.moved([touch(1, 400, 330, at: 1.3), touch(2, 440, 330, at: 1.3)]).inputs
        events += direct.ended([touch(1, 400, 330, at: 1.8), touch(2, 440, 330, at: 1.8)]).inputs
        #expect(events.scrollPhases == [.began, .changed, .ended])
        #expect(events.scrollTravel.dy == 20)
    }

    @Test func cancelReleasesADrag() {
        var direct = make()
        _ = direct.began([touch(200, 300, at: 0)])
        _ = direct.tick(time: 0.5)
        _ = direct.moved([touch(220, 300, at: 0.6)])
        #expect(direct.cancelled(time: 0.7).inputs == [.button(.left, down: false, clickCount: 1)])
        #expect(direct.cancelled(time: 0.8).isEmpty)
        #expect(direct.ended([touch(220, 300, at: 0.9)]).isEmpty)
    }

    @Test func viewportAndScrollSettingsApply() {
        var direct = make()
        direct.viewport = ViewportMapping(videoSize: CGSize(width: 100, height: 100), viewSize: CGSize(width: 200, height: 200))
        direct.epoch = 9
        direct.scrollPointsPerViewPoint = 2
        direct.configuration.naturalScrolling = false
        _ = direct.began([touch(50, 150, at: 0)])
        let events = direct.moved([touch(50, 160, at: 0.05)]).inputs + direct.moved([touch(50, 170, at: 0.2)]).inputs
        #expect(events.first == .moveAbsolute(epoch: 9, x: 16384, y: 49151))
        #expect(events.scrollTravel.dy == -20)
    }
}
