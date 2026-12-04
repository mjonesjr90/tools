import Testing
@testable import RDMedia

@Suite struct FrameGateTests {
    @Test func admitsUpToTheLimit() {
        let gate = FrameGate(limit: 3)
        #expect(gate.tryEnter())
        #expect(gate.tryEnter())
        #expect(gate.tryEnter())
        #expect(!gate.tryEnter())
        #expect(gate.inFlight == 3)
        gate.leave()
        #expect(gate.tryEnter())
        #expect(!gate.tryEnter())
    }

    @Test func leaveNeverGoesBelowZero() {
        let gate = FrameGate(limit: 1)
        gate.leave()
        gate.leave()
        #expect(gate.inFlight == 0)
        #expect(gate.tryEnter())
        #expect(!gate.tryEnter())
    }

    @Test func countsEnteredRefusedAndAbandoned() {
        let gate = FrameGate(limit: 2)
        #expect(gate.counters == FrameGate.Counters())
        #expect(gate.tryEnter())
        #expect(gate.tryEnter())
        #expect(!gate.tryEnter())
        #expect(!gate.tryEnter())
        #expect(gate.counters == FrameGate.Counters(entered: 2, refused: 2, abandoned: 0))
        // One frame was sent, the other the encoder dropped.
        gate.leave()
        gate.leave(abandoned: true)
        #expect(gate.counters == FrameGate.Counters(entered: 2, refused: 2, abandoned: 1))
        #expect(gate.inFlight == 0)
        // A leave without an enter counts nothing.
        gate.leave(abandoned: true)
        #expect(gate.counters.abandoned == 1)
        #expect(gate.tryEnter())
        #expect(gate.counters.entered == 3)
    }

    @Test func limitIsAtLeastOne() {
        #expect(FrameGate(limit: 0).limit == 1)
        #expect(FrameGate().limit == FrameGate.defaultLimit)
    }

    @Test func neverExceedsTheLimitUnderContention() async {
        let gate = FrameGate(limit: 3)
        let admitted = await withTaskGroup(of: Int.self) { group in
            for _ in 0..<16 {
                group.addTask {
                    var entered = 0
                    for _ in 0..<2_000 {
                        if gate.tryEnter() {
                            entered += 1
                            #expect(gate.inFlight <= 3)
                            gate.leave()
                        }
                    }
                    return entered
                }
            }
            return await group.reduce(0, +)
        }
        #expect(admitted > 0)
        #expect(gate.inFlight == 0)
    }
}
