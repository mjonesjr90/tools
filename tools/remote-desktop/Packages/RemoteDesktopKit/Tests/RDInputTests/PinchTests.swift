import CoreGraphics
import RDProtocol
import Testing
@testable import RDInput

extension Array where Element == TrackpadOutput {
    /// The product of every pinch step's scale, and the sum of the translations.
    var pinchTotal: (scale: CGFloat, translation: CGSize, steps: Int) {
        reduce(into: (scale: CGFloat(1), translation: CGSize.zero, steps: 0)) { total, output in
            if case .pinch(let scale, _, let translation) = output {
                total.scale *= scale
                total.translation.width += translation.width
                total.translation.height += translation.height
                total.steps += 1
            }
        }
    }
    var pinchEnds: Int { filter { $0 == .pinchEnded }.count }
}

/// Pinch recognition in both interpreters (docs/M4-DESIGN.md §7).
@Suite struct PinchTests {
    static var configuration: TrackpadConfiguration {
        var configuration = TrackpadConfiguration()
        configuration.pinchEnabled = true
        return configuration
    }

    static let viewport = ViewportMapping(videoSize: CGSize(width: 2000, height: 1000), viewSize: CGSize(width: 1000, height: 700))

    /// Both interpreters behind one face, so every case runs against each.
    enum Surface: CaseIterable, Sendable {
        case trackpad, direct
    }

    struct Pad {
        var trackpad = TrackpadInterpreter(configuration: PinchTests.configuration)
        var direct = DirectTouchInterpreter(viewport: PinchTests.viewport, epoch: 1, configuration: PinchTests.configuration)
        let surface: Surface

        mutating func began(_ samples: [TouchSample]) -> [TrackpadOutput] {
            surface == .trackpad ? trackpad.began(samples) : direct.began(samples)
        }
        mutating func moved(_ samples: [TouchSample]) -> [TrackpadOutput] {
            surface == .trackpad ? trackpad.moved(samples) : direct.moved(samples)
        }
        mutating func ended(_ samples: [TouchSample]) -> [TrackpadOutput] {
            surface == .trackpad ? trackpad.ended(samples) : direct.ended(samples)
        }
        mutating func cancelled(time: Double) -> [TrackpadOutput] {
            surface == .trackpad ? trackpad.cancelled(time: time) : direct.cancelled(time: time)
        }
        var isPinching: Bool { surface == .trackpad ? trackpad.isPinching : direct.isPinching }
        var needsTicks: Bool { surface == .trackpad ? trackpad.needsTicks : direct.needsTicks }
    }

    /// Two fingers on a horizontal line around (500, 300), `spread` apart, shifted by `shift`.
    static func fingers(spread: CGFloat, shift: CGSize = .zero, at time: Double) -> [TouchSample] {
        [
            touch(1, 500 - spread / 2 + shift.width, 300 + shift.height, at: time),
            touch(2, 500 + spread / 2 + shift.width, 300 + shift.height, at: time),
        ]
    }

    @Test(arguments: Surface.allCases)
    func spreadingTwoFingersIsAPinchAndSendsNothingToTheMac(surface: Surface) {
        var pad = Pad(surface: surface)
        var out = pad.began(Self.fingers(spread: 100, at: 0))
        // 100 pt apart to 300 pt apart, in 4 pt steps per finger, drifting 20 pt to the right.
        for step in 1...25 {
            let shift = CGSize(width: CGFloat(step) * 0.8, height: 0)
            out += pad.moved(Self.fingers(spread: 100 + CGFloat(step) * 8, shift: shift, at: Double(step) * 0.016))
        }
        #expect(pad.isPinching)
        #expect(out.inputs.isEmpty)
        #expect(out.haptics.isEmpty)
        let total = out.pinchTotal
        // Nothing is lost while the gesture was undecided: the first step covers it.
        #expect(abs(total.scale - 3) < 0.0001)
        #expect(abs(total.translation.width - 20) < 0.0001 && total.translation.height == 0)
        guard case .pinch(_, let anchor, _)? = out.last else {
            Issue.record("expected a pinch step last")
            return
        }
        #expect(abs(anchor.x - 520) < 0.0001 && anchor.y == 300)

        out = pad.ended(Self.fingers(spread: 300, shift: CGSize(width: 20, height: 0), at: 0.5))
        #expect(out == [.pinchEnded])
        #expect(!pad.isPinching && !pad.needsTicks)
    }

    @Test(arguments: Surface.allCases)
    func closingTwoFingersZoomsOut(surface: Surface) {
        var pad = Pad(surface: surface)
        var out = pad.began(Self.fingers(spread: 300, at: 0))
        for step in 1...20 { out += pad.moved(Self.fingers(spread: 300 - CGFloat(step) * 10, at: Double(step) * 0.016)) }
        #expect(abs(out.pinchTotal.scale - 1.0 / 3) < 0.0001)
        #expect(out.inputs.isEmpty)
    }

    @Test(arguments: Surface.allCases)
    func aTwoFingerPanIsStillAScroll(surface: Surface) {
        var pad = Pad(surface: surface)
        var out = pad.began(Self.fingers(spread: 100, at: 0))
        // Straight down, the fingers wobbling 3 pt closer on the way.
        for step in 1...15 {
            out += pad.moved(Self.fingers(spread: 100 - CGFloat(step) * 0.2, shift: CGSize(width: 0, height: CGFloat(step) * 3), at: Double(step) * 0.05))
        }
        out += pad.ended(Self.fingers(spread: 97, shift: CGSize(width: 0, height: 45), at: 2))
        #expect(out.pinchTotal.steps == 0 && out.pinchEnds == 0)
        #expect(out.inputs.scrollPhases.first == .began && out.inputs.scrollPhases.last == .ended)
        // Decided after 10 pt of travel (the 4th step); everything after that scrolls.
        #expect(out.inputs.scrollTravel.dy == 33)
    }

    @Test(arguments: Surface.allCases)
    func aSmallChangeOfDistanceIsNotAPinch(surface: Surface) {
        var pad = Pad(surface: surface)
        var out = pad.began(Self.fingers(spread: 200, at: 0))
        // One finger rests, the other slides 12 pt outwards: 6 % wider, and the centroid moved 6 pt.
        for step in 1...6 {
            out += pad.moved([touch(1, 400, 300, at: Double(step) * 0.05), touch(2, 600 + CGFloat(step) * 2, 300, at: Double(step) * 0.05)])
        }
        #expect(out.pinchTotal.steps == 0)
        #expect(!pad.isPinching)
    }

    @Test(arguments: Surface.allCases)
    func aTwoFingerTapIsStillARightClick(surface: Surface) {
        var pad = Pad(surface: surface)
        _ = pad.began(Self.fingers(spread: 100, at: 0))
        _ = pad.moved(Self.fingers(spread: 102, at: 0.05))
        let out = pad.ended(Self.fingers(spread: 102, at: 0.1))
        #expect(out.inputs.suffix(2) == rightClick)
        #expect(out.pinchTotal.steps == 0)
    }

    @Test(arguments: Surface.allCases)
    func liftingOneFingerAThirdFingerOrACancelEndsThePinch(surface: Surface) {
        func pinching() -> Pad {
            var pad = Pad(surface: surface)
            _ = pad.began(Self.fingers(spread: 100, at: 0))
            _ = pad.moved(Self.fingers(spread: 160, at: 0.1))
            #expect(pad.isPinching)
            return pad
        }
        var lifted = pinching()
        #expect(lifted.ended([touch(2, 580, 300, at: 0.2)]) == [.pinchEnded])
        // The finger that stays does nothing more, and its lift is not a tap.
        #expect(lifted.moved([touch(1, 300, 300, at: 0.3)]).isEmpty)
        #expect(lifted.ended([touch(1, 300, 300, at: 0.4)]).isEmpty)

        var third = pinching()
        #expect(third.began([touch(3, 500, 400, at: 0.2)]) == [.pinchEnded])
        #expect(third.moved(Self.fingers(spread: 200, at: 0.3)).isEmpty)

        var cancelled = pinching()
        #expect(cancelled.cancelled(time: 0.2) == [.pinchEnded])
        #expect(!cancelled.isPinching)
    }

    @Test(arguments: Surface.allCases)
    func fingersThatMeetDoNotDivideByZero(surface: Surface) {
        var pad = Pad(surface: surface)
        var out = pad.began(Self.fingers(spread: 60, at: 0))
        for spread in stride(from: CGFloat(50), through: 0, by: -10) { out += pad.moved(Self.fingers(spread: spread, at: 0.1)) }
        out += pad.moved(Self.fingers(spread: 40, at: 0.2))
        let total = out.pinchTotal
        #expect(total.scale.isFinite && total.scale > 0)
        for case .pinch(let scale, _, _) in out { #expect(scale.isFinite && scale > 0) }
    }

    @Test func withoutTheSwitchNothingPinches() {
        var configuration = Self.configuration
        configuration.pinchEnabled = false
        var pad = TrackpadInterpreter(configuration: configuration)
        var out = pad.began(Self.fingers(spread: 100, at: 0))
        for step in 1...10 { out += pad.moved(Self.fingers(spread: 100 + CGFloat(step) * 10, at: Double(step) * 0.016)) }
        #expect(out.pinchTotal.steps == 0 && !pad.isPinching)
        #expect(TrackpadConfiguration().pinchEnabled == false)
    }
}
