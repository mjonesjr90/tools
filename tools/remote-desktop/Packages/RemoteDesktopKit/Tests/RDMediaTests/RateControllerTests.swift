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
        // Without it both count, but each cuts from the target: the sender was not busy, so the
        // little that was delivered says nothing about the link.
        let blind = trace(rttMs: nil)
        #expect(blind.changes.map(\.bitrate) == [Int(0.75 * Double(start)), Int(0.75 * Double(Int(0.75 * Double(start))))])
        #expect(blind.controller.state != .floor)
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

        // Then quiet: no increase for 4 s after the last decrease, then + 8 % a second (steady, not ramp-up).
        run.run(seconds: 3.75)
        #expect(run.bitrate == 4_500_000)
        #expect(run.controller.state == .backoff)
        run.tick()
        #expect(run.bitrate == Int(4_500_000 * 1.08))
        #expect(run.controller.state == .steady)
        run.run(seconds: 0.75)
        #expect(run.bitrate == Int(4_500_000 * 1.08))
        run.tick()
        #expect(run.bitrate == Int(Double(Int(4_500_000 * 1.08)) * 1.08))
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
        // Without the dip 60 fps would have come at 11 s. Now: growth resumes at 13 s (above the
        // mark again), so 60 fps comes at 18 s.
        run.run(seconds: 8.75)
        #expect(run.controller.rate.fps == 30)
        run.tick()
        #expect(run.controller.rate.fps == 60)
        #expect(run.time == .seconds(18))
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

    @Test func resolutionComesBackAfterThirtyQuietSecondsAboveTwiceTheMinimum() throws {
        var run = Run(Self.limits(start: 400_000))
        run.run(seconds: 2)
        run.run(seconds: 5.25, used: 0.3, Self.refused)
        #expect(run.controller.rate.scale == 0.75)
        let steppedAt = run.time
        // The link recovers. The bitrate grows first; the size follows 30 s after the step.
        var upAt: Duration?
        for _ in 0..<200 {
            run.tick()
            if upAt == nil, run.controller.rate.scale == 1 { upAt = run.time }
        }
        let up = try #require(upAt)
        #expect(up - steppedAt == .seconds(30))
        #expect(run.changes.last { $0.scale == 1 }.map { $0.bitrate >= 800_000 } == true)
    }

    @Test func noResolutionStepsWhenTheyAreNotAllowed() {
        var run = Run(Self.limits(start: 400_000, scaleSteps: false))
        run.run(seconds: 60, used: 0.3, Self.refused)
        #expect(run.controller.rate == VideoRate(bitrate: 400_000, fps: 30, scale: 1))
        #expect(run.changes.allSatisfy { $0.scale == 1 })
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
