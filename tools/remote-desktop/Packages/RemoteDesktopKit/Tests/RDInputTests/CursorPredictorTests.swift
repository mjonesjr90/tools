import CoreGraphics
import RDProtocol
import Testing
@testable import RDInput

@Suite struct CursorPredictorTests {
    static let display = CGSize(width: 1000, height: 500)
    static let start = ContinuousClock.now

    /// A report with the pointer at a normalized position on the streamed display.
    static func report(ack: UInt32, x: Double, y: Double, visible: Bool = true, onStreamed: Bool = true, shape: UInt16 = 0) -> CursorReport {
        CursorReport(
            ackSeq: ack, displayID: 1, x: UInt16((x * 65535).rounded()), y: UInt16((y * 65535).rounded()), visible: visible,
            onStreamedDisplay: onStreamed, shapeID: shape)
    }

    static func predictor() -> CursorPredictor {
        var predictor = CursorPredictor()
        predictor.setDisplay(pointSize: display)
        return predictor
    }

    static func near(_ position: (x: Double, y: Double)?, _ x: Double, _ y: Double) -> Bool {
        guard let position else { return false }
        return abs(position.x - x) < 0.0001 && abs(position.y - y) < 0.0001
    }

    @Test func nothingIsKnownBeforeTheFirstReport() {
        var predictor = Self.predictor()
        #expect(predictor.position == nil && !predictor.isVisible && predictor.shapeID == 0)
        predictor.sent(seq: 1, .moveRelative(dx: 10, dy: 10))
        #expect(predictor.position == nil)
        predictor.received(Self.report(ack: 0, x: 0.5, y: 0.5, shape: 7))
        #expect(Self.near(predictor.position, 0.51, 0.52))
        #expect(predictor.isVisible && predictor.shapeID == 7)
    }

    @Test func unacknowledgedRelativeMovesAreAddedToTheReport() {
        var predictor = Self.predictor()
        predictor.received(Self.report(ack: 0, x: 0.5, y: 0.5))
        predictor.sent(seq: 1, .moveRelative(dx: 100, dy: 50))
        predictor.sent(seq: 2, .key(.ansiA, .down))
        predictor.sent(seq: 3, .moveRelative(dx: -20, dy: 0))
        #expect(predictor.pendingCount == 2)
        #expect(Self.near(predictor.position, 0.58, 0.6))
        // The agent applied the first move: the report moved, the rest is still added.
        predictor.received(Self.report(ack: 2, x: 0.6, y: 0.6))
        #expect(Self.near(predictor.position, 0.58, 0.6))
        predictor.received(Self.report(ack: 3, x: 0.58, y: 0.6))
        #expect(predictor.pendingCount == 0)
        #expect(Self.near(predictor.position, 0.58, 0.6))
    }

    @Test func theMacStopsThePointerAtTheEdgeAfterEveryMove() {
        var predictor = Self.predictor()
        predictor.received(Self.report(ack: 0, x: 0.9, y: 0.5))
        predictor.sent(seq: 1, .moveRelative(dx: 500, dy: 0))
        predictor.sent(seq: 2, .moveRelative(dx: -100, dy: -1000))
        // Right edge first, then 100 points back and up to the top.
        #expect(Self.near(predictor.position, 0.9, 0))
    }

    @Test func theNewestAbsoluteMoveWinsAndLaterRelativeMovesAddToIt() {
        var predictor = Self.predictor()
        predictor.received(Self.report(ack: 0, x: 0.1, y: 0.1))
        predictor.sent(seq: 1, .moveAbsolute(epoch: 0, x: 65535, y: 0))
        predictor.sent(seq: 2, .moveAbsolute(epoch: 0, x: 32768, y: 32768))
        predictor.sent(seq: 3, .moveRelative(dx: 100, dy: 0))
        #expect(Self.near(predictor.position, 0.6, 0.5))
    }

    @Test func movesStillInTheOutboxAreAddedOnTop() {
        var predictor = Self.predictor()
        predictor.received(Self.report(ack: 0, x: 0.5, y: 0.5))
        predictor.sent(seq: 1, .moveRelative(dx: 100, dy: 0))
        let waiting: [InputEvent] = [.moveRelative(dx: 100, dy: 100), .button(.left, down: true, clickCount: 1), .moveRelative(dx: .nan, dy: 0)]
        #expect(Self.near(predictor.position(adding: waiting), 0.7, 0.7))
        #expect(Self.near(predictor.position, 0.6, 0.5))
    }

    @Test func withoutTheDisplaySizeThePositionFollowsTheReportsAndTouches() {
        var predictor = CursorPredictor()
        predictor.received(Self.report(ack: 0, x: 0.5, y: 0.5))
        predictor.sent(seq: 1, .moveRelative(dx: 100, dy: 50))
        #expect(Self.near(predictor.position, 0.5, 0.5))
        predictor.sent(seq: 2, .moveAbsolute(epoch: 0, x: 0, y: 65535))
        #expect(Self.near(predictor.position, 0, 1))
        predictor.setDisplay(pointSize: CGSize(width: 0, height: 10))
        #expect(Self.near(predictor.position, 0, 1))
    }

    @Test func aPointerOnAnotherDisplayHasNoPositionUntilATouchBringsItBack() {
        var predictor = Self.predictor()
        predictor.received(Self.report(ack: 0, x: 0.5, y: 0.5, onStreamed: false))
        #expect(predictor.position == nil && !predictor.isVisible)
        predictor.sent(seq: 1, .moveRelative(dx: 10, dy: 0))
        #expect(predictor.position == nil)
        predictor.sent(seq: 2, .moveAbsolute(epoch: 0, x: 0, y: 0))
        #expect(Self.near(predictor.position, 0, 0))
        // Hidden by the Mac but on the display: still a position, not visible.
        predictor.received(Self.report(ack: 2, x: 0, y: 0, visible: false))
        #expect(Self.near(predictor.position, 0, 0) && !predictor.isVisible)
    }

    @Test func sequenceNumbersWrap() {
        var predictor = Self.predictor()
        predictor.received(Self.report(ack: .max - 1, x: 0.5, y: 0.5))
        predictor.sent(seq: .max, .moveRelative(dx: 100, dy: 0))
        predictor.sent(seq: 0, .moveRelative(dx: 100, dy: 0))
        predictor.sent(seq: 1, .moveRelative(dx: 100, dy: 0))
        #expect(Self.near(predictor.position, 0.8, 0.5))
        predictor.received(Self.report(ack: 0, x: 0.7, y: 0.5))
        #expect(predictor.pendingCount == 1)
        #expect(Self.near(predictor.position, 0.8, 0.5))
    }

    @Test func tooManyOrTooOldPendingMovesFallBackToTheReport() {
        var predictor = Self.predictor()
        predictor.received(Self.report(ack: 0, x: 0.5, y: 0.5), at: Self.start)
        for seq in 1...UInt32(CursorPredictor.maxPending) { predictor.sent(seq: seq, .moveRelative(dx: 0.1, dy: 0), at: Self.start) }
        #expect(predictor.pendingCount == CursorPredictor.maxPending)
        predictor.sent(seq: 600, .moveRelative(dx: 10, dy: 0), at: Self.start)
        #expect(predictor.pendingCount == 1)
        #expect(Self.near(predictor.position, 0.51, 0.5))

        // Unacknowledged for over a second: dropped at the next move or report.
        predictor.sent(seq: 601, .moveRelative(dx: 10, dy: 0), at: Self.start + .milliseconds(1100))
        #expect(predictor.pendingCount == 1)
        predictor.received(Self.report(ack: 0, x: 0.5, y: 0.5), at: Self.start + .milliseconds(2300))
        #expect(predictor.pendingCount == 0)
        #expect(Self.near(predictor.position, 0.5, 0.5))
    }

    @Test func resetForgetsEverything() {
        var predictor = Self.predictor()
        predictor.received(Self.report(ack: 0, x: 0.5, y: 0.5, shape: 3))
        predictor.sent(seq: 1, .moveRelative(dx: 10, dy: 0))
        predictor.reset()
        #expect(predictor.position == nil && predictor.pendingCount == 0 && predictor.shapeID == 0)
    }
}
