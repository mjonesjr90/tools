import RDProtocol
import Testing
@testable import RDInput

@Suite struct InputOutboxTests {
    private func events(_ drained: [(seq: UInt32, event: InputEvent)]) -> [InputEvent] { drained.map(\.event) }

    @Test func relativeMovesSum() {
        var outbox = InputOutbox()
        outbox.enqueue(.moveRelative(dx: 1, dy: 2))
        outbox.enqueue(.moveRelative(dx: 3, dy: -5))
        outbox.enqueue(.moveRelative(dx: 0.5, dy: 0))
        #expect(events(outbox.drain()) == [.moveRelative(dx: 4.5, dy: -3)])
        #expect(outbox.isEmpty)
    }

    @Test func absoluteMovesKeepTheNewestWithinAnEpoch() {
        var outbox = InputOutbox()
        outbox.enqueue(.moveAbsolute(epoch: 1, x: 1, y: 1))
        outbox.enqueue(.moveAbsolute(epoch: 1, x: 2, y: 2))
        outbox.enqueue(.moveAbsolute(epoch: 2, x: 3, y: 3))
        outbox.enqueue(.moveAbsolute(epoch: 2, x: 4, y: 4))
        #expect(events(outbox.drain()) == [.moveAbsolute(epoch: 1, x: 2, y: 2), .moveAbsolute(epoch: 2, x: 4, y: 4)])
    }

    @Test func scrollsMergeOnlyWhileChangingOrCoasting() {
        var outbox = InputOutbox()
        outbox.enqueue(.scroll(dx: 0, dy: 1, phase: .began, momentum: .none, lineUnits: false))
        outbox.enqueue(.scroll(dx: 0, dy: 1, phase: .began, momentum: .none, lineUnits: false))
        outbox.enqueue(.scroll(dx: 1, dy: 2, phase: .changed, momentum: .none, lineUnits: false))
        outbox.enqueue(.scroll(dx: 1, dy: 3, phase: .changed, momentum: .none, lineUnits: false))
        outbox.enqueue(.scroll(dx: 0, dy: 0, phase: .ended, momentum: .none, lineUnits: false))
        outbox.enqueue(.scroll(dx: 0, dy: 0, phase: .none, momentum: .begin, lineUnits: false))
        outbox.enqueue(.scroll(dx: 0, dy: 4, phase: .none, momentum: .continue, lineUnits: false))
        outbox.enqueue(.scroll(dx: 0, dy: 3, phase: .none, momentum: .continue, lineUnits: false))
        outbox.enqueue(.scroll(dx: 0, dy: 0, phase: .none, momentum: .end, lineUnits: false))
        // Wheel ticks (no phase) and mismatched units stay separate.
        outbox.enqueue(.scroll(dx: 0, dy: 1, phase: .none, momentum: .none, lineUnits: true))
        outbox.enqueue(.scroll(dx: 0, dy: 1, phase: .none, momentum: .none, lineUnits: true))
        #expect(
            events(outbox.drain()) == [
                .scroll(dx: 0, dy: 1, phase: .began, momentum: .none, lineUnits: false),
                .scroll(dx: 0, dy: 1, phase: .began, momentum: .none, lineUnits: false),
                .scroll(dx: 2, dy: 5, phase: .changed, momentum: .none, lineUnits: false),
                .scroll(dx: 0, dy: 0, phase: .ended, momentum: .none, lineUnits: false),
                .scroll(dx: 0, dy: 0, phase: .none, momentum: .begin, lineUnits: false),
                .scroll(dx: 0, dy: 7, phase: .none, momentum: .continue, lineUnits: false),
                .scroll(dx: 0, dy: 0, phase: .none, momentum: .end, lineUnits: false),
                .scroll(dx: 0, dy: 1, phase: .none, momentum: .none, lineUnits: true),
                .scroll(dx: 0, dy: 1, phase: .none, momentum: .none, lineUnits: true),
            ])
    }

    @Test func orderIsKeptAcrossKinds() {
        var outbox = InputOutbox()
        let script: [InputEvent] = [
            .moveRelative(dx: 1, dy: 0), .button(.left, down: true, clickCount: 1), .moveRelative(dx: 1, dy: 0),
            .button(.left, down: false, clickCount: 1), .key(.ansiA, .down), .key(.ansiA, .down), .key(.ansiA, .up),
            .text("a"), .text("a"), .releaseAll, .releaseAll, .moveRelative(dx: 2, dy: 2),
        ]
        script.forEach { outbox.enqueue($0) }
        // Nothing merged: no two neighbours are the same continuous kind.
        #expect(events(outbox.drain()) == script)
    }

    @Test func sequenceNumbersAreContiguousFromOne() {
        var outbox = InputOutbox()
        #expect(outbox.lastSeq == 0)
        outbox.enqueue(.key(.ansiA, .down))
        outbox.enqueue(.moveRelative(dx: 1, dy: 1))
        outbox.enqueue(.moveRelative(dx: 1, dy: 1))
        #expect(outbox.drain().map(\.seq) == [1, 2])
        #expect(outbox.drain().isEmpty)
        outbox.enqueue(.key(.ansiA, .up))
        #expect(outbox.drain().map(\.seq) == [3])
        #expect(outbox.lastSeq == 3)
    }
}
