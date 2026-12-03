import Foundation
import Testing
@testable import RDMedia

private typealias Output = FrameReorderBuffer.Output

@Suite struct FrameReorderBufferTests {
    let start = ContinuousClock.now
    func at(_ milliseconds: Int) -> ContinuousClock.Instant { start.advanced(by: .milliseconds(milliseconds)) }

    func delivered(_ outputs: [FrameReorderBuffer.Output]) -> [UInt32] {
        outputs.compactMap { if case .deliver(let frame) = $0 { frame.frameID } else { nil } }
    }

    @Test func inOrderFramesPassStraightThrough() {
        var buffer = FrameReorderBuffer()
        #expect(buffer.insert(Frames.make(0, keyframe: true), now: at(0)) == [.deliver(Frames.make(0, keyframe: true))])
        #expect(delivered(buffer.insert(Frames.make(1), now: at(1))) == [1])
        #expect(delivered(buffer.insert(Frames.make(2), now: at(2))) == [2])
        #expect(buffer.heldCount == 0)
        #expect(buffer.droppedCount == 0)
    }

    @Test func swappedPairIsReordered() {
        var buffer = FrameReorderBuffer()
        _ = buffer.insert(Frames.make(0, keyframe: true), now: at(0))
        #expect(buffer.insert(Frames.make(2), now: at(1)) == [])
        #expect(buffer.heldCount == 1)
        #expect(delivered(buffer.insert(Frames.make(1), now: at(2))) == [1, 2])
        #expect(buffer.heldCount == 0)
    }

    @Test func framesArrivingBeforeTheFirstKeyframeWait() {
        // The first keyframe is large, so later frames often finish first.
        var buffer = FrameReorderBuffer()
        #expect(buffer.insert(Frames.make(1), now: at(0)) == [])
        #expect(buffer.insert(Frames.make(2), now: at(1)) == [])
        #expect(delivered(buffer.insert(Frames.make(0, keyframe: true), now: at(2))) == [0, 1, 2])
        #expect(!buffer.isAwaitingKeyframe)
    }

    @Test func lateAndDuplicateFramesAreDropped() {
        var buffer = FrameReorderBuffer()
        _ = buffer.insert(Frames.make(0, keyframe: true), now: at(0))
        _ = buffer.insert(Frames.make(1), now: at(1))
        #expect(buffer.insert(Frames.make(1), now: at(2)) == [])
        #expect(buffer.insert(Frames.make(0, keyframe: true), now: at(2)) == [])
        #expect(buffer.droppedCount == 2)
        _ = buffer.insert(Frames.make(3), now: at(3))
        _ = buffer.insert(Frames.make(3), now: at(3))
        #expect(buffer.droppedCount == 3)
        #expect(buffer.heldCount == 1)
    }

    @Test func gapByCountRequestsAKeyframe() {
        var buffer = FrameReorderBuffer(configuration: .init(maxHeld: 3))
        _ = buffer.insert(Frames.make(0, keyframe: true), now: at(0))
        #expect(buffer.insert(Frames.make(2), now: at(1)) == [])
        #expect(buffer.insert(Frames.make(3), now: at(2)) == [])
        #expect(buffer.insert(Frames.make(4), now: at(3)) == [])
        #expect(buffer.insert(Frames.make(5), now: at(4)) == [.requestKeyframe])
        #expect(buffer.isAwaitingKeyframe)
    }

    @Test func gapByTimeoutRequestsAKeyframe() {
        var buffer = FrameReorderBuffer(configuration: .init(maxWait: .milliseconds(200)))
        _ = buffer.insert(Frames.make(0, keyframe: true), now: at(0))
        _ = buffer.insert(Frames.make(2), now: at(10))
        #expect(buffer.tick(now: at(100)) == [])
        #expect(buffer.tick(now: at(209)) == [])
        #expect(buffer.tick(now: at(210)) == [.requestKeyframe])
        #expect(buffer.isAwaitingKeyframe)
    }

    @Test func tickWithNothingHeldDoesNothing() {
        var buffer = FrameReorderBuffer()
        #expect(buffer.tick(now: at(10_000)) == [])
        _ = buffer.insert(Frames.make(0, keyframe: true), now: at(0))
        #expect(buffer.tick(now: at(20_000)) == [])
    }

    @Test func missingFrameTurningUpAfterTheGapDoesNotCancelTheWait() {
        // The missing frame turns up just after we gave up. A keyframe has already been asked
        // for, so the buffer stays consistent and waits for it.
        var buffer = FrameReorderBuffer(configuration: .init(maxHeld: 1))
        _ = buffer.insert(Frames.make(0, keyframe: true), now: at(0))
        _ = buffer.insert(Frames.make(2), now: at(1))
        #expect(buffer.insert(Frames.make(3), now: at(2)) == [.requestKeyframe])
        #expect(buffer.insert(Frames.make(1), now: at(3)) == [])
        #expect(buffer.isAwaitingKeyframe)
    }

    @Test func keyframeResynchronisesAndReleasesItsSuccessors() {
        var buffer = FrameReorderBuffer(configuration: .init(maxHeld: 2))
        _ = buffer.insert(Frames.make(0, keyframe: true), now: at(0))
        _ = buffer.insert(Frames.make(2), now: at(1))
        _ = buffer.insert(Frames.make(3), now: at(2))
        #expect(buffer.insert(Frames.make(4), now: at(3)) == [.requestKeyframe])
        // Frames after the forced keyframe can beat it here, and must survive.
        #expect(buffer.insert(Frames.make(11), now: at(4)) == [])
        #expect(buffer.insert(Frames.make(12), now: at(5)) == [])
        let outputs = buffer.insert(Frames.make(10, keyframe: true), now: at(6))
        #expect(delivered(outputs) == [10, 11, 12])
        #expect(!buffer.isAwaitingKeyframe)
        #expect(buffer.heldCount == 0)
        #expect(delivered(buffer.insert(Frames.make(13), now: at(7))) == [13])
        // 2, 3 and 4 were skipped.
        #expect(buffer.droppedCount == 3)
    }

    @Test func keyframeAheadOfExpectedSkipsStraightToIt() {
        var buffer = FrameReorderBuffer()
        _ = buffer.insert(Frames.make(0, keyframe: true), now: at(0))
        // 1 and 2 have not arrived, but 3 is a keyframe: no need to wait for them.
        #expect(delivered(buffer.insert(Frames.make(3, keyframe: true), now: at(1))) == [3])
        #expect(buffer.insert(Frames.make(1), now: at(2)) == [])
        #expect(buffer.insert(Frames.make(2), now: at(2)) == [])
        #expect(buffer.droppedCount == 2)
        #expect(delivered(buffer.insert(Frames.make(4), now: at(3))) == [4])
    }

    @Test func requestsAreRateLimitedAndRepeatWhileWaiting() {
        var buffer = FrameReorderBuffer(configuration: .init(maxHeld: 1, keyframeRequestInterval: .milliseconds(500)))
        _ = buffer.insert(Frames.make(0, keyframe: true), now: at(0))
        _ = buffer.insert(Frames.make(2), now: at(1))
        #expect(buffer.insert(Frames.make(3), now: at(2)) == [.requestKeyframe])
        #expect(buffer.insert(Frames.make(4), now: at(100)) == [])
        #expect(buffer.tick(now: at(400)) == [])
        #expect(buffer.tick(now: at(502)) == [.requestKeyframe])
        #expect(buffer.tick(now: at(600)) == [])
        #expect(buffer.insert(Frames.make(5), now: at(1002)) == [.requestKeyframe])
    }

    @Test func heldFramesAreBoundedWhileAwaitingAKeyframe() {
        var buffer = FrameReorderBuffer(configuration: .init(maxHeld: 4))
        _ = buffer.insert(Frames.make(0, keyframe: true), now: at(0))
        for id in UInt32(2)...40 {
            _ = buffer.insert(Frames.make(id), now: at(Int(id)))
        }
        #expect(buffer.isAwaitingKeyframe)
        #expect(buffer.heldCount == 4)
        // The newest are the ones kept.
        #expect(delivered(buffer.insert(Frames.make(36, keyframe: true), now: at(50))) == [36, 37, 38, 39, 40])
    }

    @Test func awaitKeyframeWithholdsFramesUntilOneArrives() {
        var buffer = FrameReorderBuffer()
        _ = buffer.insert(Frames.make(0, keyframe: true), now: at(0))
        #expect(buffer.awaitKeyframe(now: at(1)) == [.requestKeyframe])
        #expect(buffer.awaitKeyframe(now: at(2)) == [])  // rate limited
        #expect(buffer.insert(Frames.make(1), now: at(3)) == [])
        #expect(buffer.insert(Frames.make(2), now: at(4)) == [])
        // The keyframe may reuse the expected ID or be later; both resynchronise.
        #expect(delivered(buffer.insert(Frames.make(3, keyframe: true), now: at(5))) == [3])
        #expect(!buffer.isAwaitingKeyframe)
    }

    @Test func keyframeAtExactlyTheExpectedIDWhileAwaiting() {
        var buffer = FrameReorderBuffer()
        _ = buffer.insert(Frames.make(0, keyframe: true), now: at(0))
        _ = buffer.awaitKeyframe(now: at(1))
        #expect(delivered(buffer.insert(Frames.make(1, keyframe: true), now: at(2))) == [1])
        #expect(delivered(buffer.insert(Frames.make(2), now: at(3))) == [2])
    }

    @Test func frameIDWrapAround() {
        var buffer = FrameReorderBuffer(firstFrameID: .max - 1)
        // Start near the end of the counter, then cross it.
        #expect(delivered(buffer.insert(Frames.make(.max - 1, keyframe: true), now: at(0))) == [.max - 1])
        #expect(buffer.insert(Frames.make(0), now: at(1)) == [])  // early, held
        #expect(delivered(buffer.insert(Frames.make(.max), now: at(2))) == [.max, 0])
        #expect(delivered(buffer.insert(Frames.make(1), now: at(3))) == [1])
        // A frame from before the wrap is late, not far in the future.
        #expect(buffer.insert(Frames.make(.max - 5), now: at(4)) == [])
        #expect(buffer.droppedCount == 1)
        #expect(FrameReorderBuffer.distance(from: .max, to: 1) == 2)
        #expect(FrameReorderBuffer.distance(from: 1, to: .max) == -2)
    }

    @Test(arguments: 0..<30 as Range<UInt64>)
    func anyBoundedShuffleComesOutInOrder(seed: UInt64) {
        var rng = SplitMix64(seed: seed)
        var buffer = FrameReorderBuffer(configuration: .init(maxHeld: 64, maxWait: .seconds(60)))
        var frames = (0..<200).map { Frames.make(UInt32($0), keyframe: $0 == 0) }
        // Shuffle within windows of 8, so no frame is more than 8 places from home.
        for windowStart in stride(from: 0, to: frames.count, by: 8) {
            frames[windowStart..<min(windowStart + 8, frames.count)].shuffle(using: &rng)
        }
        var out: [UInt32] = []
        for (index, frame) in frames.enumerated() {
            out += delivered(buffer.insert(frame, now: at(index)))
        }
        #expect(out == Array(0..<200))
        #expect(buffer.droppedCount == 0)
    }
}
