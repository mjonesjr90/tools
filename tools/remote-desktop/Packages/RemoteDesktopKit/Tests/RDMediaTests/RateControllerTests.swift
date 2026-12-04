import Testing
@testable import RDMedia

/// Scripted samples with a fake clock: one every 250 ms, as the session feeds them.
@Suite struct RateControllerTests {
    /// 2034 × 1326, the iPhone Duo's unzoomed stream.
    static let pixels = 2034 * 1326

    /// Drives a controller the way the session does, with a made-up link.
    struct Run {
        var controller: RateController
        var time: Duration = .zero
        var changes: [VideoRate] = []
        let step: Duration = .milliseconds(250)

        init(_ limits: RateController.Limits, tuning: RateController.Tuning = .init()) {
            controller = RateController(limits: limits, tuning: tuning)
        }

        /// One interval in which the encoder used `used` of the target (1 = all of it) and
        /// nothing was wrong, unless `change` says otherwise.
        @discardableResult
        mutating func tick(used: Double = 1, _ change: (inout RateController.Sample) -> Void = { _ in }) -> VideoRate? {
            time += step
            let frames = controller.rate.fps / 4
            var sample = RateController.Sample(
                time: time, sentBytes: Int(Double(controller.rate.bitrate) * used / 8 / 4), framesOffered: frames, sendDelayMs: 3)
            change(&sample)
            let result = controller.update(sample)
            if let result {
                changes.append(result)
                #expect(result == controller.rate)
            }
            return result
        }

        mutating func run(seconds: Double, used: Double = 1, _ change: (inout RateController.Sample) -> Void = { _ in }) {
            for _ in 0..<Int(seconds * 4) { tick(used: used, change) }
        }

        var bitrate: Int { controller.rate.bitrate }
    }

    static func limits(
        max: Int = 11_000_000, start: Int? = nil, min: Int = 400_000, maxFps: Int = 60, scaleSteps: Bool = true,
        pixels: Int = pixels
    ) -> RateController.Limits {
        .init(minBitrate: min, maxBitrate: max, startBitrate: start, maxFps: maxFps, allowsScaleSteps: scaleSteps, pixelCount: pixels)
    }

    static func refused(_ sample: inout RateController.Sample) { sample.framesRefused = sample.framesOffered / 2 }

    // MARK: Start and limits

    @Test func startsAtTheStartBitrateWithinTheLimits() {
        #expect(RateController(limits: Self.limits()).rate == VideoRate(bitrate: 4_000_000, fps: 60, scale: 1))
        #expect(RateController(limits: Self.limits(max: 3_000_000)).rate.bitrate == 3_000_000)
        #expect(RateController(limits: Self.limits(start: 7_500_000)).rate.bitrate == 7_500_000)
        #expect(RateController(limits: Self.limits(start: 99_000_000)).rate.bitrate == 11_000_000)
        #expect(RateController(limits: Self.limits(start: 1)).rate.bitrate == 400_000)
        // A ceiling under the usual minimum pulls the minimum down with it.
        let tiny = RateController.Limits(maxBitrate: 250_000, pixelCount: Self.pixels)
        #expect(tiny.minBitrate == 250_000 && tiny.startBitrate == 250_000)
        let controller = RateController(limits: Self.limits())
        #expect(controller.state == .rampUp)
        #expect(controller.lastReason == "start")
        // Starting at the ceiling, there is nothing to ramp up to.
        #expect(RateController(limits: Self.limits(max: 3_000_000)).state == .steady)
        // A start too thin for 60 fps begins at 30; a stream that may only do 30 stays there.
        #expect(RateController(limits: Self.limits(start: 1_500_000)).rate.fps == 30)
        #expect(RateController(limits: Self.limits(maxFps: 30)).rate.fps == 30)
    }

    @Test func rampsUpToTheCeilingWhileTheEncoderUsesTheTarget() {
        var run = Run(Self.limits())
        run.run(seconds: 1.75)
        // Nothing is judged during the first keyframe's grace time.
        #expect(run.changes.isEmpty)
        run.run(seconds: 8.25)
        // × 1.25 a second: 4 → 5 → 6.25 → 7.8 → 9.8 → 11 (the ceiling).
        #expect(run.changes.map(\.bitrate) == [5_000_000, 6_250_000, 7_812_500, 9_765_625, 11_000_000])
        #expect(run.controller.state == .steady)
        #expect(run.controller.lastReason == "ceiling")
        run.run(seconds: 10)
        #expect(run.bitrate == 11_000_000)
        #expect(run.changes.count == 5)
    }

    @Test func neverGrowsWhileTheScreenIsStill() {
        var run = Run(Self.limits())
        // A still screen: the encoder sends a twentieth of what it may.
        run.run(seconds: 30, used: 0.05)
        #expect(run.changes.isEmpty)
        #expect(run.bitrate == 4_000_000)
        #expect(run.controller.state == .rampUp)
        // Activity: now it probes. Just under the 70 % mark still does not count.
        run.run(seconds: 3, used: 0.65)
        #expect(run.changes.isEmpty)
        run.run(seconds: 1.25, used: 0.8)
        #expect(run.bitrate == 5_000_000)
        #expect(run.controller.lastReason == "probe")
    }

    @Test func anEncoderThatDropsFramesCountsAsUsingItsBudget() {
        var run = Run(Self.limits())
        run.run(seconds: 4, used: 0.5) { $0.framesDroppedByEncoder = 1 }
        #expect(run.bitrate > 4_000_000)
    }

    // MARK: Decrease

    @Test func oneOveruseCutsToThreeQuartersOfWhatWasDelivered() {
        var run = Run(Self.limits(max: 8_000_000, start: 8_000_000))
        run.run(seconds: 2.5, used: 0.75)
        #expect(run.changes.isEmpty)
        // The link carried 75 % of the target and the gate refused 7 of 15 captures.
        let cut = run.tick(used: 0.75, Self.refused)
        #expect(cut?.bitrate == Int(0.75 * 0.75 * 8_000_000))
        #expect(run.controller.state == .backoff)
        #expect(run.controller.lastReason == "gate 47% refused")
    }

    @Test func aCutNeverGoesBelowHalfTheTargetTimesTheFactorInOneStep() {
        var run = Run(Self.limits(start: 8_000_000))
        // A still screen, then one bad interval: almost nothing was "delivered", which says
        // nothing about the link.
        run.run(seconds: 3, used: 0.02)
        let cut = run.tick(used: 0.02, Self.refused)
        #expect(cut?.bitrate == 3_000_000)
    }

    /// From a real `rate.csv` (M3 phone, mostly a still screen, RTT about 75 ms): after ten still
    /// seconds one 26 KiB frame took 113 ms to send, later another took 73 ms. The first cut the
    /// target from 2.33 to 0.87 Mbit/s and the second took it to the floor, where a still screen
    /// kept it for over a minute.
    @Test func aSlowSendOnAStillScreenDoesNotCollapseTheBitrate() {
        let start = 2_331_936
        func trace(rttMs: Double?) -> Run {
            var run = Run(Self.limits(start: start, maxFps: 30))
            run.run(seconds: 10, used: 0) { $0.rttMs = rttMs }
            run.tick(used: 0) {
                $0.sentBytes = 210_824 / 8
                $0.framesOffered = 1
                $0.sendDelayMs = 113
                $0.rttMs = rttMs
            }
            run.run(seconds: 27, used: 0) { $0.rttMs = rttMs }
            run.tick(used: 0) {
                $0.sentBytes = 246_832 / 8
                $0.framesOffered = 5
                $0.sendDelayMs = 73
                $0.rttMs = rttMs
            }
            run.run(seconds: 30, used: 0) { $0.rttMs = rttMs }
            return run
        }
        // With the round-trip time known, a send that took about one round trip is not overuse.
        #expect(trace(rttMs: 75).changes.isEmpty)
        // Without it both count, but each cuts from the target (the sender was not busy, so the
        // little that was delivered says nothing about the link), and two quiet seconds later the
        // rate is on its way back, still screen or not.
        let blind = trace(rttMs: nil)
        #expect(blind.changes.map(\.bitrate).min() == Int(0.75 * Double(start)))
        #expect(blind.changes.filter { $0.bitrate < start }.count == 4)
        #expect(blind.bitrate == start)
    }

    @Test func aSlowSendWhileBusyCutsFromWhatWasDelivered() {
        var run = Run(Self.limits(max: 8_000_000, start: 8_000_000))
        run.run(seconds: 2.5, used: 0.8)
        let cut = run.tick(used: 0.8) {
            $0.sendDelayMs = 300
            $0.rttMs = 75
        }
        #expect(cut?.bitrate == Int(0.75 * 0.8 * 8_000_000))
        #expect(run.controller.lastReason == "send delay 300 ms")
    }

    @Test func theRoundTripTimeRaisesTheSendDelayLimit() {
        var run = Run(Self.limits(start: 8_000_000, maxFps: 30))
        run.run(seconds: 3) {
            $0.sendDelayMs = 140
            $0.rttMs = 75
        }
        #expect(run.bitrate >= 8_000_000)
        run.tick {
            $0.sendDelayMs = 145
            $0.rttMs = 75
        }
        #expect(run.bitrate < 8_000_000)
    }

    @Test func holdOffTimersAfterADecrease() {
        var run = Run(Self.limits(max: 8_000_000, start: 8_000_000))
        run.run(seconds: 2.5)
        run.tick(used: 1, Self.refused)
        let afterFirst = run.bitrate
        #expect(afterFirst == 6_000_000)
        // More overuse inside 1.5 s changes nothing (the encoder has not followed yet)…
        run.run(seconds: 1.25, Self.refused)
        #expect(run.bitrate == afterFirst)
        // …at 1.5 s it cuts again.
        run.tick(used: 1, Self.refused)
        #expect(run.bitrate == 4_500_000)
        #expect(run.changes.count == 2)

        // Then quiet: nothing for 2 s after the last overuse, then back towards the 8 Mbit/s that
        // worked, × 1.25 a second.
        run.run(seconds: 1.75)
        #expect(run.bitrate == 4_500_000)
        #expect(run.controller.state == .backoff)
        run.tick()
        #expect(run.bitrate == 5_625_000)
        #expect(run.controller.state == .rampUp && run.controller.lastReason == "recover")
        run.run(seconds: 0.75)
        #expect(run.bitrate == 5_625_000)
        run.tick()
        #expect(run.bitrate == 7_031_250)
        run.run(seconds: 1)
        #expect(run.bitrate == 8_000_000)
        #expect(run.controller.state == .steady)
    }

    @Test func aLinkAtItsLimitIsNotPushedOverEveryFewSeconds() {
        // The link carries 6.5 Mbit/s: any target above that is refused.
        var run = Run(Self.limits(max: 20_000_000, start: 6_000_000))
        var overuses: [Duration] = []
        for _ in 0..<(120 * 4) {
            let over = run.bitrate > 6_500_000
            run.tick(used: over ? 6_500_000 / Double(run.bitrate) : 1) { if over { Self.refused(&$0) } }
            if over { overuses.append(run.time) }
        }
        // Each failed probe is followed by the way back to the rate before it, and a pause there.
        #expect(overuses.count <= 12)
        let late = run.changes.suffix(20).map(\.bitrate)
        #expect(late.allSatisfy { $0 >= 4_500_000 && $0 <= 7_100_000 })
        // Most of the time is spent near what the link carries, not climbing back from a cut.
        #expect(run.bitrate >= 6_000_000)
    }

    @Test func eachOveruseSignalIsRecognised() {
        func reason(_ change: @escaping (inout RateController.Sample) -> Void) -> String {
            var run = Run(Self.limits(start: 8_000_000))
            // The client reports 40 ms while all is well.
            for index in 0..<12 { run.tick { if index % 4 == 0 { $0.clientLatencyMs = 40 } } }
            #expect(run.changes.isEmpty || run.bitrate > 8_000_000)
            let before = run.bitrate
            run.tick(used: 1, change)
            return run.bitrate < before ? run.controller.lastReason : "none"
        }
        #expect(reason { $0.framesRefused = 3 } == "gate 20% refused")
        // 2 of 15 is under 15 %; and with fewer than 4 offered the share means nothing.
        #expect(reason { $0.framesRefused = 2 } == "none")
        #expect(reason { $0.framesOffered = 3; $0.framesRefused = 3 } == "none")
        // 60 fps: the limit is max(2 frames, 40 ms) = 40 ms.
        #expect(reason { $0.sendDelayMs = 85 } == "send delay 85 ms")
        #expect(reason { $0.sendDelayMs = 39 } == "none")
        // Latency: more than max(60 ms, 50 %) above the 20-second minimum of 40 ms.
        #expect(reason { $0.clientLatencyMs = 180 } == "latency +140 ms")
        #expect(reason { $0.clientLatencyMs = 95 } == "none")
        #expect(reason { $0.retransmitFraction = 0.07 } == "retransmit 7%")
        #expect(reason { $0.retransmitFraction = 0.04 } == "none")
        #expect(reason { $0.rttMs = 900 } == "none")
    }

    @Test func theSendDelayLimitFollowsTheFrameRate() {
        // At 30 fps two frame intervals are 67 ms.
        var run = Run(Self.limits(start: 8_000_000, maxFps: 30))
        run.run(seconds: 3) { $0.sendDelayMs = 60 }
        #expect(run.bitrate >= 8_000_000)
        run.tick { $0.sendDelayMs = 70 }
        #expect(run.bitrate < 8_000_000)
    }

    @Test func latencyIsJudgedAgainstItsTwentySecondMinimum() {
        var run = Run(Self.limits(max: 4_000_000))
        // A slow path: 200 ms is normal here, so 280 ms (+ 40 %) is not overuse…
        run.run(seconds: 5) { $0.clientLatencyMs = 200 }
        run.run(seconds: 5) { $0.clientLatencyMs = 280 }
        #expect(run.bitrate == 4_000_000)
        // …and 310 ms (+ 55 %) is.
        run.tick { $0.clientLatencyMs = 310 }
        #expect(run.bitrate < 4_000_000)
        // Once the old minimum is more than 20 s back, the new level is the baseline.
        var settled = Run(Self.limits(max: 4_000_000))
        settled.run(seconds: 3) { $0.clientLatencyMs = 200 }
        settled.run(seconds: 21) { $0.clientLatencyMs = 290 }
        settled.tick { $0.clientLatencyMs = 320 }
        #expect(settled.bitrate == 4_000_000)
    }

    @Test func aKeyframeIsNotHeldAgainstTheLink() {
        var run = Run(Self.limits(start: 6_000_000))
        // The first two seconds: the first keyframe goes out, sends are slow, captures are refused.
        run.run(seconds: 1.75) { $0.sendDelayMs = 400; $0.framesRefused = $0.framesOffered }
        #expect(run.bitrate == 6_000_000)
        run.run(seconds: 3)
        let before = run.bitrate
        // The client asks for a keyframe: the same again, for two seconds.
        run.controller.keyframeExpected(at: run.time)
        run.run(seconds: 1.75) { $0.sendDelayMs = 400 }
        #expect(run.bitrate == before)
        // After that it counts.
        run.run(seconds: 0.5) { $0.sendDelayMs = 400 }
        #expect(run.bitrate < before)
    }

    // MARK: Frame rate

    @Test func frameRateHalvesWhenTheBitrateIsThinAndReturnsWithHysteresis() throws {
        // 0.012 bit/px at 60 fps is 1.94 Mbit/s for this size; the way back is above 3.88 Mbit/s for 5 s.
        var run = Run(Self.limits(start: 3_000_000))
        #expect(run.controller.rate.fps == 60)
        run.run(seconds: 2.25, used: 0.1)
        run.tick(used: 0.1, Self.refused)
        // 3 Mbit/s × 0.5 (floor on "delivered") × 0.75 = 1.125 Mbit/s: too thin for 60.
        #expect(run.controller.rate == VideoRate(bitrate: 1_125_000, fps: 30, scale: 1))
        #expect(run.controller.lastReason.hasPrefix("fps 30"))

        // Growing back: 30 fps holds until the bitrate has been above 3.88 Mbit/s for 5 s.
        var crossedAt: Duration?
        var backAt: Duration?
        for _ in 0..<200 {
            run.tick()
            if crossedAt == nil, run.bitrate > 3_883_000 { crossedAt = run.time }
            if backAt == nil, run.controller.rate.fps == 60 { backAt = run.time }
        }
        let crossed = try #require(crossedAt)
        let back = try #require(backAt)
        #expect(back - crossed == .seconds(5))
        #expect(run.changes.filter { $0.fps == 60 }.allSatisfy { $0.bitrate > 3_883_000 })
    }

    @Test func aDipBelowTheUpperMarkRestartsTheWait() {
        var run = Run(Self.limits(max: 5_000_000, start: 1_500_000))
        #expect(run.controller.rate.fps == 30)
        // × 1.25 a second from t = 2 s: above the mark (3.88 Mbit/s) from t = 6 s, at the ceiling at 7 s.
        run.run(seconds: 8.75)
        #expect(run.controller.rate == VideoRate(bitrate: 5_000_000, fps: 30, scale: 1))
        // t = 9 s, three seconds into the wait: a cut to 3.75 Mbit/s, under the mark.
        run.tick(used: 1, Self.refused)
        #expect(run.bitrate == 3_750_000)
        // Without the dip 60 fps would have come at 11 s. Now: the way back starts at 11 s (above
        // the mark again at once), so 60 fps comes at 16 s.
        run.run(seconds: 6.75)
        #expect(run.controller.rate.fps == 30)
        run.tick()
        #expect(run.controller.rate.fps == 60)
        #expect(run.time == .seconds(16))
    }

    @Test func aStreamLimitedToThirtyNeverGoesHigherOrLower() {
        var run = Run(Self.limits(maxFps: 30))
        run.run(seconds: 20)
        run.run(seconds: 30, Self.refused)
        run.run(seconds: 30)
        #expect(run.changes.allSatisfy { $0.fps == 30 })
    }

    // MARK: Resolution

    @Test func resolutionStepsOnlyAtTheFloorAfterFiveSecondsOfOveruse() throws {
        var run = Run(Self.limits(start: 2_000_000))
        run.run(seconds: 2)
        // A link that carries next to nothing: down to the floor in a few cuts, scale untouched on the way.
        var reachedFloorAt: Duration?
        var steppedAt: Duration?
        for _ in 0..<80 {
            run.tick(used: 0.3, Self.refused)
            if reachedFloorAt == nil, run.bitrate == 400_000 { reachedFloorAt = run.time }
            if steppedAt == nil, run.controller.rate.scale < 1 { steppedAt = run.time }
            if steppedAt != nil { break }
        }
        let floor = try #require(reachedFloorAt)
        let stepped = try #require(steppedAt)
        #expect(run.changes.filter { $0.bitrate > 400_000 }.allSatisfy { $0.scale == 1 })
        #expect(stepped - floor == .seconds(5))
        #expect(run.controller.rate == VideoRate(bitrate: 400_000, fps: 30, scale: 0.75))
        #expect(run.controller.state == .floor)
        #expect(run.controller.lastReason == "scale 0.75")

        // The new size starts with a keyframe (2 s not judged), then another 5 s of overuse: 0.5. No further.
        run.run(seconds: 6.75, used: 0.3, Self.refused)
        #expect(run.controller.rate.scale == 0.75)
        run.run(seconds: 0.5, used: 0.3, Self.refused)
        #expect(run.controller.rate.scale == 0.5)
        run.run(seconds: 30, used: 0.3, Self.refused)
        #expect(run.controller.rate == VideoRate(bitrate: 400_000, fps: 30, scale: 0.5))
    }

    @Test func scatteredOveruseAtTheFloorDoesNotStepTheResolution() {
        var run = Run(Self.limits(start: 400_000))
        run.run(seconds: 2)
        // One bad interval every three seconds, for a minute: never five continuous seconds.
        for index in 0..<240 { run.tick(used: 0.3) { if index % 12 == 0 { Self.refused(&$0) } } }
        #expect(run.controller.rate.scale == 1)
    }

    @Test func resolutionComesBackAfterTenQuietSeconds() throws {
        var run = Run(Self.limits(start: 400_000))
        run.run(seconds: 2)
        run.run(seconds: 5.25, used: 0.3, Self.refused)
        #expect(run.controller.rate.scale == 0.75)
        let steppedAt = run.time
        // The link recovers. The size follows 10 s after the last overuse, whatever the bitrate.
        var upAt: Duration?
        for _ in 0..<200 {
            run.tick()
            if upAt == nil, run.controller.rate.scale == 1 { upAt = run.time }
        }
        let up = try #require(upAt)
        #expect(up - steppedAt == .seconds(10))
    }

    @Test func aStillScreenGetsItsResolutionBackToo() throws {
        var run = Run(Self.limits(start: 400_000))
        run.run(seconds: 2)
        run.run(seconds: 5.25, used: 0.3, Self.refused)
        #expect(run.controller.rate.scale == 0.75)
        // Nothing moves: the bitrate has no reason to grow, the link is healthy all the same.
        run.run(seconds: 9.75, used: 0)
        #expect(run.controller.rate.scale == 0.75)
        run.tick(used: 0)
        #expect(run.controller.rate == VideoRate(bitrate: 400_000, fps: 30, scale: 1))
    }

    @Test func aStepUpThatFailsMakesTheNextOneWaitThirtySeconds() throws {
        var run = Run(Self.limits(start: 400_000))
        run.run(seconds: 2)
        run.run(seconds: 5.25, used: 0.3, Self.refused)
        run.run(seconds: 10, used: 0.5)
        #expect(run.controller.rate.scale == 1)
        // The full size is too much for this link: overuse again (after the keyframe's grace), and down.
        run.run(seconds: 2)
        run.run(seconds: 5.25, used: 0.3, Self.refused)
        #expect(run.controller.rate.scale == 0.75)
        let downAt = run.time
        var upAt: Duration?
        for _ in 0..<200 {
            run.tick(used: 0.5)
            if upAt == nil, run.controller.rate.scale == 1 { upAt = run.time }
        }
        #expect(try #require(upAt) - downAt == .seconds(30))
        // That one held: the wait is short again.
        run.run(seconds: 5.25, used: 0.3, Self.refused)
        #expect(run.controller.rate.scale == 0.75)
    }

    @Test func aDeadLinkDoesNotStepTheResolution() {
        var run = Run(Self.limits(start: 2_000_000, maxFps: 30))
        run.run(seconds: 3)
        // Nothing gets through for 30 s: sends hang, captures are refused.
        var delay = 0.0
        for _ in 0..<120 {
            delay += 250
            run.tick(used: 0) {
                $0.sendDelayMs = delay
                $0.framesRefused = $0.framesOffered
            }
        }
        #expect(run.controller.rate == VideoRate(bitrate: 400_000, fps: 30, scale: 1))
        #expect(run.controller.state == .floor)
    }

    @Test func noResolutionStepsWhenTheyAreNotAllowed() {
        var run = Run(Self.limits(start: 400_000, scaleSteps: false))
        run.run(seconds: 60, used: 0.3, Self.refused)
        #expect(run.controller.rate == VideoRate(bitrate: 400_000, fps: 30, scale: 1))
        #expect(run.changes.allSatisfy { $0.scale == 1 })
    }

    // MARK: A real outage

    /// From a real `rate.csv` (Wi-Fi, 30 fps, mostly a still screen), one row a second: time,
    /// bits sent, captures refused and frames dropped by the encoder (both running totals), worst
    /// send delay in ms, RTT in ms. The phone went into airplane mode twice (11:56–11:59 and
    /// 12:14–12:26); from 12:27 the link is as good as before.
    static let outage: [(time: String, sentBits: Int, refused: Int, dropped: Int, sendDelayMs: Double, rttMs: Double)] = [
        ("11:44", 0, 0, 53, 0.0, 16),
        ("11:45", 3224, 0, 56, 0.9, 17),
        ("11:47", 474552, 0, 59, 6.5, 17),
        ("11:48", 0, 0, 59, 0.0, 20),
        ("11:49", 561112, 0, 60, 34.1, 9),
        ("11:50", 1143360, 0, 60, 6.9, 7),
        ("11:51", 0, 0, 60, 0.0, 13),
        ("11:52", 252664, 0, 60, 112.4, 28),
        ("11:53", 0, 0, 60, 0.0, 30),
        ("11:54", 169976, 0, 60, 9.1, 22),
        ("11:55", 0, 0, 60, 0.0, 25),
        ("11:56", 0, 0, 60, 970.5, 25),
        ("11:57", 0, 0, 60, 1984.1, 25),
        ("11:58", 0, 1, 60, 3021.3, 25),
        ("11:59", 546224, 2, 60, 3906.0, 21),
        ("12:00", 7048, 2, 60, 0.9, 39),
        ("12:01", 486560, 2, 60, 10.6, 44),
        ("12:02", 7824, 2, 60, 1.0, 46),
        ("12:03", 2632, 2, 60, 0.6, 39),
        ("12:04", 2384, 2, 60, 0.7, 34),
        ("12:06", 2224, 2, 60, 0.8, 30),
        ("12:07", 549104, 2, 66, 12.8, 16),
        ("12:08", 6592, 2, 94, 0.9, 16),
        ("12:09", 36176, 2, 114, 1.0, 15),
        ("12:10", 298992, 2, 114, 10.3, 16),
        ("12:11", 232752, 2, 114, 7.4, 19),
        ("12:12", 1784, 2, 114, 0.6, 29),
        ("12:13", 21824, 2, 114, 76.8, 29),
        ("12:14", 0, 2, 114, 1103.1, 29),
        ("12:15", 0, 2, 114, 2135.4, 29),
        ("12:16", 0, 2, 114, 3157.5, 29),
        ("12:17", 0, 2, 114, 4195.9, 29),
        ("12:18", 0, 2, 114, 5220.9, 29),
        ("12:19", 0, 3, 134, 673.7, 29),
        ("12:20", 0, 22, 144, 1704.4, 29),
        ("12:21", 0, 27, 144, 2743.0, 29),
        ("12:22", 0, 27, 144, 3768.5, 29),
        ("12:23", 0, 27, 144, 4794.6, 29),
        ("12:24", 0, 27, 144, 5822.5, 29),
        ("12:25", 0, 29, 144, 6859.2, 29),
        ("12:26", 319928, 30, 144, 7774.1, 22),
        ("12:27", 0, 30, 145, 0.0, 28),
        ("12:28", 0, 30, 147, 0.0, 28),
        ("12:29", 0, 30, 148, 0.0, 31),
        ("12:30", 12088, 30, 159, 1.4, 23),
        ("12:31", 22784, 30, 159, 1.4, 22),
        ("12:32", 0, 30, 159, 0.0, 25),
        ("12:33", 0, 30, 159, 0.0, 27),
        ("12:34", 0, 30, 159, 0.0, 25),
        ("12:35", 44360, 30, 159, 1.3, 19),
        ("12:36", 201472, 30, 159, 35.1, 26),
        ("12:37", 0, 30, 159, 0.0, 40),
        ("12:38", 5216, 30, 159, 1.1, 34),
        ("12:39", 357592, 30, 173, 82.5, 41),
        ("12:40", 11064, 30, 201, 1.2, 32),
        ("12:41", 11664, 30, 211, 1.1, 40),
        ("12:42", 0, 30, 211, 0.0, 41),
        ("12:44", 0, 30, 211, 0.0, 44),
        ("12:45", 0, 30, 211, 0.0, 52),
        ("12:46", 12664, 30, 220, 1.2, 25),
        ("12:47", 0, 30, 220, 0.0, 37),
        ("12:48", 0, 30, 220, 0.0, 42),
        ("12:49", 0, 30, 220, 0.0, 47),
        ("12:50", 1488, 30, 220, 1.2, 47),
        ("12:51", 336624, 30, 220, 10.3, 13),
        ("12:52", 376680, 30, 228, 8.7, 41),
        ("12:53", 4472, 30, 257, 0.8, 32),
        ("12:54", 18216, 30, 263, 1.2, 22),
        ("12:55", 1288, 30, 263, 0.7, 22),
        ("12:56", 0, 30, 263, 0.0, 25),
        ("12:57", 0, 30, 263, 0.0, 32),
        ("12:58", 4232, 30, 263, 1.0, 38),
        ("12:59", 435264, 30, 271, 142.0, 31),
        ("13:00", 5416, 30, 299, 1.2, 42),
        ("13:01", 12840, 30, 312, 1.2, 21),
        ("13:02", 0, 30, 312, 0.0, 41),
        ("13:03", 1504, 30, 312, 1.1, 47),
        ("13:04", 1496, 30, 312, 1.1, 43),
        ("13:05", 35344, 30, 312, 1.2, 32),
        ("13:06", 566112, 30, 322, 16.3, 17),
        ("13:07", 74464, 30, 336, 1.3, 11),
        ("13:08", 263392, 30, 336, 7.7, 12),
        ("13:09", 0, 30, 336, 0.0, 14),
        ("13:10", 3120, 30, 336, 1.2, 33),
        ("13:11", 0, 30, 336, 0.0, 35),
    ]

    /// Replays `outage` the way the session samples it: four intervals a second.
    static func replayOutage() -> (run: Run, atRow: [String: VideoRate], rows: [(time: String, rate: VideoRate)]) {
        // The stream was at 2.33 Mbit/s, probing slowly (its fast start long over), when the excerpt starts.
        var run = Run(Self.limits(max: 2_325_756, start: 2_325_756, maxFps: 30))
        run.run(seconds: 5, used: 0)
        _ = run.controller.setLimits(Self.limits(start: 2_325_756, maxFps: 30))
        #expect(run.controller.state == .steady)
        var rows: [(time: String, rate: VideoRate)] = []
        var previous = (refused: 0, dropped: 53)
        for row in outage {
            // The viewer's latency report, once a second: about 45 ms, and what the frames that
            // waited out the first outage looked like when they arrived.
            let latency: [String: Double] = ["12:00": 870, "12:01": 870, "12:02": 400, "12:03": 250, "12:04": 180, "12:06": 140]
            for quarter in 0..<4 {
                let stuck = row.sendDelayMs > 500
                run.tick(used: 0) {
                    // What was sent in the second arrives in its first interval (a burst), or
                    // spread over all four; neither changes what the controller does here.
                    $0.sentBytes = row.sentBits / 8 / 4
                    $0.framesOffered = 7
                    $0.framesRefused = quarter == 0 ? row.refused - previous.refused : 0
                    $0.framesDroppedByEncoder = quarter == 0 ? row.dropped - previous.dropped : 0
                    // A send that hangs is seen in every interval; a slow one in the interval it ended.
                    $0.sendDelayMs = stuck || quarter == 0 ? row.sendDelayMs : 0
                    $0.rttMs = row.rttMs
                    if quarter == 0 { $0.clientLatencyMs = latency[row.time] ?? 45 }
                }
            }
            previous = (row.refused, row.dropped)
            rows.append((row.time, run.controller.rate))
        }
        return (run, Dictionary(uniqueKeysWithValues: rows.map { ($0.time, $0.rate) }), rows)
    }

    @Test func anOutageIsNotCapacity() throws {
        let replay = Self.replayOutage()
        // The bitrate falls while nothing gets through (that is fine)…
        #expect(try #require(replay.atRow["12:25"]).bitrate == 400_000)
        // …but the picture keeps its size: no step at 12:07 or 12:19, or ever.
        #expect(replay.run.changes.allSatisfy { $0.scale == 1 })
    }

    @Test func afterAnOutageTheRateComesBackInSeconds() throws {
        let replay = Self.replayOutage()
        // 12:26 is the last second with a hung send. Two quiet seconds, then × 1.25 a second on a
        // screen that hardly moves: past 1.7 Mbit/s eight seconds after the link returned, and at
        // the rate from before the outage two seconds later. (It took over a minute to reach 0.54.)
        #expect(try #require(replay.atRow["12:27"]).bitrate == 400_000)
        #expect(try #require(replay.atRow["12:34"]).bitrate >= 1_700_000)
        #expect(try #require(replay.atRow["12:36"]).bitrate >= 2_700_000)
        // The first, short outage (11:56–11:59) recovers the same way before the second begins.
        #expect(try #require(replay.atRow["12:13"]).bitrate >= 1_700_000)
        // Afterwards one slow send (142 ms at 12:59) costs a quarter for three seconds, no more.
        #expect(replay.rows.drop { $0.time < "12:36" }.allSatisfy { $0.rate.bitrate >= 2_000_000 })
        #expect(replay.run.bitrate >= 2_700_000)
    }

    @Test func theWayBackStopsAtTheRateThatWorked() {
        var run = Run(Self.limits(max: 3_000_000, start: 3_000_000))
        run.run(seconds: 3, used: 0)
        _ = run.controller.setLimits(Self.limits(start: 3_000_000))
        // A dead link for 12 s takes the 3 Mbit/s target to the floor.
        run.run(seconds: 12, used: 0) { $0.sendDelayMs = 3000 }
        #expect(run.bitrate == 400_000)
        // A still screen for a minute: back to 3 Mbit/s and not a bit further (nothing shows
        // that the link carries more).
        run.run(seconds: 60, used: 0)
        #expect(run.bitrate == 3_000_000)
        #expect(run.controller.state == .steady)
        let recovery = run.changes.drop { $0.bitrate > 400_000 }.dropFirst().map(\.bitrate)
        #expect(recovery.count == 10 && recovery.last == 3_000_000)
    }

    @Test func aStarvingEncoderCannotKeepTheRateAtTheFloor() {
        // At the floor, a still screen, and the encoder dropping frames because 0.4 Mbit/s is
        // not enough for what does change: no overuse in that, and a reason to grow.
        var run = Run(Self.limits(start: 400_000))
        #expect(run.controller.state == .floor)
        run.run(seconds: 20, used: 0.1) { $0.framesDroppedByEncoder = 3 }
        #expect(run.changes.allSatisfy { $0.bitrate > 400_000 && $0.scale == 1 })
        #expect(run.bitrate > 1_500_000)
        // The same after an outage, on the way back and beyond it.
        var after = Run(Self.limits(start: 1_000_000))
        after.run(seconds: 3, used: 0)
        after.run(seconds: 12, used: 0) { $0.sendDelayMs = 3000 }
        #expect(after.bitrate == 400_000)
        after.run(seconds: 20, used: 0.1) { $0.framesDroppedByEncoder = 3 }
        #expect(after.bitrate > 1_000_000)
    }

    // MARK: Limits

    @Test func setLimitsClampsAtOnce() {
        var run = Run(Self.limits(start: 8_000_000))
        run.run(seconds: 3)
        // The path became a relay: 3 Mbit/s.
        let relayed = run.controller.setLimits(Self.limits(max: 3_000_000))
        #expect(relayed?.bitrate == 3_000_000)
        #expect(run.controller.rate.bitrate == 3_000_000)
        #expect(run.controller.lastReason == "limits")
        #expect(run.controller.state == .steady)
        // The same limits again change nothing.
        #expect(run.controller.setLimits(Self.limits(max: 3_000_000)) == nil)
        // A higher ceiling does not raise the rate by itself; probing does.
        #expect(run.controller.setLimits(Self.limits(max: 11_000_000)) == nil)
        run.run(seconds: 3)
        #expect(run.bitrate > 3_000_000 && run.bitrate <= 11_000_000)

        // A higher minimum pulls the rate up; a frame-rate cap applies at once.
        var low = RateController(limits: Self.limits(start: 400_000))
        #expect(low.setLimits(Self.limits(min: 1_000_000))?.bitrate == 1_000_000)
        var fast = RateController(limits: Self.limits(start: 8_000_000))
        #expect(fast.rate.fps == 60)
        #expect(fast.setLimits(Self.limits(maxFps: 30)) == VideoRate(bitrate: 8_000_000, fps: 30, scale: 1))
    }

    @Test func turningScaleStepsOffRestoresFullSize() {
        var run = Run(Self.limits(start: 400_000))
        run.run(seconds: 2)
        run.run(seconds: 5.25, used: 0.3, Self.refused)
        #expect(run.controller.rate.scale == 0.75)
        #expect(run.controller.setLimits(Self.limits(scaleSteps: false))?.scale == 1)
    }

    @Test func aNewPictureSizeKeepsTheScaleAndItsKeyframeIsNotJudged() {
        var run = Run(Self.limits(start: 400_000))
        run.run(seconds: 2)
        run.run(seconds: 5.25, used: 0.3, Self.refused)
        #expect(run.controller.rate.scale == 0.75)
        run.run(seconds: 2)
        // The client zoomed: a larger box. The scale multiplies that one too.
        #expect(run.controller.setLimits(Self.limits(pixels: 3024 * 1964)) == nil)
        let before = run.controller.rate
        #expect(before.scale == 0.75)
        // The restart's keyframe: two seconds in which nothing is judged at all…
        run.run(seconds: 1.75, used: 0.3, Self.refused)
        #expect(run.controller.rate == before)
        // …and then five seconds of trouble for the next step, counted from there.
        run.run(seconds: 4.75, used: 0.3, Self.refused)
        #expect(run.controller.rate.scale == 0.75)
        run.run(seconds: 0.5, used: 0.3, Self.refused)
        #expect(run.controller.rate.scale == 0.5)
    }

    // MARK: Invariants

    @Test(arguments: 0..<40 as Range<UInt64>)
    func neverLeavesTheLimitsWhateverTheSamples(seed: UInt64) {
        var rng = SplitMix64(seed: seed)
        let minimum = Int.random(in: 100_000...1_000_000, using: &rng)
        let maximum = Int.random(in: minimum...20_000_000, using: &rng)
        var limits = RateController.Limits(
            minBitrate: minimum, maxBitrate: maximum, startBitrate: Int.random(in: 0...30_000_000, using: &rng),
            maxFps: Bool.random(using: &rng) ? 60 : 30, pixelCount: Int.random(in: 100_000...8_000_000, using: &rng))
        var controller = RateController(limits: limits)
        var time = Duration.zero
        for step in 0..<2_000 {
            time += .milliseconds(Int.random(in: 1...600, using: &rng))
            let offered = Int.random(in: 0...20, using: &rng)
            let sample = RateController.Sample(
                time: time, sentBytes: Int.random(in: 0...2_000_000, using: &rng), framesOffered: offered,
                framesRefused: Int.random(in: 0...offered, using: &rng),
                framesDroppedByEncoder: Int.random(in: 0...2, using: &rng),
                sendDelayMs: Double.random(in: 0...300, using: &rng),
                clientLatencyMs: Bool.random(using: &rng) ? Double.random(in: 0...500, using: &rng) : nil,
                retransmitFraction: Bool.random(using: &rng) ? Double.random(in: 0...0.2, using: &rng) : nil)
            let result = controller.update(sample)
            if step % 97 == 0 {
                limits.maxBitrate = Int.random(in: minimum...20_000_000, using: &rng)
                _ = controller.setLimits(limits)
            }
            let rate = controller.rate
            if let result, step % 97 != 0 { #expect(result == rate) }
            #expect(rate.bitrate >= limits.minBitrate && rate.bitrate <= limits.maxBitrate)
            #expect(rate.fps == 30 || rate.fps == limits.maxFps)
            #expect([1, 0.75, 0.5].contains(rate.scale))
            if rate.scale < 1 { #expect(limits.allowsScaleSteps) }
        }
    }
}
