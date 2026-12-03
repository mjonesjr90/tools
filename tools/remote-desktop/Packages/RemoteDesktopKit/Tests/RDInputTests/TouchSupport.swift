import CoreGraphics
import Foundation
import RDProtocol
@testable import RDInput

func touch(_ id: Int, _ x: CGFloat, _ y: CGFloat, at time: TimeInterval) -> TouchSample {
    TouchSample(id: id, location: CGPoint(x: x, y: y), time: time)
}

func touch(_ x: CGFloat, _ y: CGFloat, at time: TimeInterval) -> TouchSample {
    touch(1, x, y, at: time)
}

extension Array where Element == TrackpadOutput {
    var inputs: [InputEvent] {
        compactMap { if case .input(let event) = $0 { event } else { nil } }
    }
    var haptics: [HapticKind] {
        compactMap { if case .haptic(let kind) = $0 { kind } else { nil } }
    }
}

extension Array where Element == InputEvent {
    /// The sum of every relative move.
    var relativeTravel: (dx: Float, dy: Float) {
        reduce(into: (dx: Float(0), dy: Float(0))) { total, event in
            if case .moveRelative(let dx, let dy) = event {
                total.dx += dx
                total.dy += dy
            }
        }
    }
    /// The sum of every scroll delta.
    var scrollTravel: (dx: Float, dy: Float) {
        reduce(into: (dx: Float(0), dy: Float(0))) { total, event in
            if case .scroll(let dx, let dy, _, _, _) = event {
                total.dx += dx
                total.dy += dy
            }
        }
    }
    var scrollPhases: [ScrollPhase] {
        compactMap { if case .scroll(_, _, let phase, .none, _) = $0 { phase } else { nil } }
    }
    var momentumPhases: [MomentumPhase] {
        compactMap { if case .scroll(_, _, .none, let momentum, _) = $0, momentum != .none { momentum } else { nil } }
    }
}

let leftClick: [InputEvent] = [.button(.left, down: true, clickCount: 1), .button(.left, down: false, clickCount: 1)]
let rightClick: [InputEvent] = [.button(.right, down: true, clickCount: 1), .button(.right, down: false, clickCount: 1)]
