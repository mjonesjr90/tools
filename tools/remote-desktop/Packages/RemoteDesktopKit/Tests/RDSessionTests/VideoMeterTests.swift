import Testing
@testable import RDSession

@Suite struct VideoMeterTests {
    let start = ContinuousClock.now

    func at(_ milliseconds: Int) -> ContinuousClock.Instant { start + .milliseconds(milliseconds) }

    @Test func intervalsAddUpAndReset() {
        var meter = VideoMeter()
        meter.sending(readyAt: at(0))
        meter.sent(bytes: 1000, readyAt: at(0), now: at(4))
        meter.sending(readyAt: at(16))
        meter.sent(bytes: 500, readyAt: at(16), now: at(46))
        #expect(meter.takeInterval(now: at(50)) == .init(bytes: 1500, frames: 2, worstDelayMs: 30))
        #expect(meter.takeInterval(now: at(60)) == .init())
        #expect(meter.totalFrames == 2)
    }

    @Test func aSendThatHasNotReturnedCountsAsDelay() {
        var meter = VideoMeter()
        meter.sending(readyAt: at(100))
        // Nothing was sent in this interval, but a frame has been waiting for 400 ms.
        #expect(meter.takeInterval(now: at(500)) == .init(bytes: 0, frames: 0, worstDelayMs: 400))
        #expect(meter.lastSecond(now: at(500)).worstDelayMs == 400)
        meter.sent(bytes: 10, readyAt: at(100), now: at(900))
        #expect(meter.takeInterval(now: at(1000)) == .init(bytes: 10, frames: 1, worstDelayMs: 800))
        // And once it is back, nothing is stuck any more.
        #expect(meter.takeInterval(now: at(1250)).worstDelayMs == 0)
    }

    @Test func aFailedSendCountsNoBytes() {
        var meter = VideoMeter()
        meter.sending(readyAt: at(0))
        meter.sent(bytes: 0, readyAt: at(0), now: at(20))
        #expect(meter.takeInterval(now: at(30)) == .init(bytes: 0, frames: 0, worstDelayMs: 20))
        #expect(meter.totalFrames == 0)
    }

    @Test func theLastSecondSlides() {
        var meter = VideoMeter()
        for index in 0..<120 {
            // 60 fps, 2500 bytes a frame: 1.2 Mbit/s.
            let ready = at(index * 1000 / 60)
            meter.sending(readyAt: ready)
            meter.sent(bytes: 2500, readyAt: ready, now: ready + .milliseconds(index == 100 ? 25 : 2))
        }
        let second = meter.lastSecond(now: at(2000))
        #expect((59...61).contains(second.fps))
        #expect((1_180_000...1_220_000).contains(second.bitrate))
        #expect(second.worstDelayMs == 25)
        // A second of silence later, nothing is left.
        #expect(meter.lastSecond(now: at(3100)) == .init())
    }
}
