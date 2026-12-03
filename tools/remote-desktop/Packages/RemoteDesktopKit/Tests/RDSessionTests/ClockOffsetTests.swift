import RDProtocol
import Testing
@testable import RDSession

@Suite struct ClockOffsetTests {
    @Test func rttAndOffsetFromOnePong() throws {
        var estimator = ClockOffsetEstimator()
        // Sent at 1000, back at 1040: 40 µs round trip. The peer read 5020 at our 1020, so its clock is 4000 ahead.
        let recorded1 = estimator.record(Pong(id: 1, sentAt: 1000, receivedAt: 5020), now: 1040)
        let sample = try #require(recorded1)
        #expect(sample.rttMs == 0.04)
        #expect(sample.smoothedRttMs == 0.04)
        #expect(sample.clockOffsetMicroseconds == 4000)
        #expect(estimator.latest == sample)
    }

    @Test func peerClockBehindGivesNegativeOffset() throws {
        var estimator = ClockOffsetEstimator()
        let recorded2 = estimator.record(Pong(id: 1, sentAt: 10_000, receivedAt: 2_000), now: 10_200)
        let sample = try #require(recorded2)
        #expect(sample.clockOffsetMicroseconds == 2_000 - 10_100)
    }

    @Test func offsetComesFromTheFastestRecentExchange() throws {
        var estimator = ClockOffsetEstimator(windowSize: 3)
        // A slow, asymmetric exchange gives a skewed offset...
        _ = estimator.record(Pong(id: 1, sentAt: 0, receivedAt: 1_900), now: 2_000)
        // ...and a fast one a good offset (500), which wins.
        let recorded3 = estimator.record(Pong(id: 2, sentAt: 3_000, receivedAt: 3_550), now: 3_100)
        let fast = try #require(recorded3)
        #expect(fast.clockOffsetMicroseconds == 500)
        // Once the fast sample leaves the window, the estimate follows the newer ones.
        _ = estimator.record(Pong(id: 3, sentAt: 4_000, receivedAt: 5_200), now: 4_400)
        _ = estimator.record(Pong(id: 4, sentAt: 5_000, receivedAt: 6_200), now: 5_400)
        let recorded4 = estimator.record(Pong(id: 5, sentAt: 6_000, receivedAt: 7_200), now: 6_400)
        let later = try #require(recorded4)
        #expect(later.clockOffsetMicroseconds == 1_000)
    }

    private func rtt(_ estimator: inout ClockOffsetEstimator, _ id: UInt32, ms: UInt64) -> Double {
        let sentAt = UInt64(id) * 1_000_000
        return estimator.record(Pong(id: id, sentAt: sentAt, receivedAt: 0), now: sentAt + ms * 1000)?.smoothedRttMs ?? -1
    }

    @Test func smoothedRttIsSeededWithTheMinimumOfTheFirstThree() {
        var estimator = ClockOffsetEstimator()
        // The first exchanges race the handshake and capture start-up.
        #expect(rtt(&estimator, 1, ms: 400) == 400)
        #expect(rtt(&estimator, 2, ms: 30) == 30)
        #expect(rtt(&estimator, 3, ms: 250) == 30)
        // From the fourth sample on it is an ordinary moving average.
        #expect(abs(rtt(&estimator, 4, ms: 40) - 32) < 0.0001)
    }

    @Test func smoothingMovesAFifthOfTheWay() {
        var estimator = ClockOffsetEstimator()
        for id in 1...3 { _ = rtt(&estimator, UInt32(id), ms: 10) }
        #expect(abs(rtt(&estimator, 4, ms: 20) - 12) < 0.0001)
        #expect(abs(rtt(&estimator, 5, ms: 12) - 12) < 0.0001)
        #expect(estimator.latest?.rttMs == 12)
    }

    @Test func pongFromTheFutureIsIgnored() {
        var estimator = ClockOffsetEstimator()
        #expect(estimator.record(Pong(id: 1, sentAt: 500, receivedAt: 0), now: 100) == nil)
        #expect(estimator.latest == nil)
    }
}
