/// What the video pipeline should run at: the encoder's target, the capture frame rate, and the
/// resolution step applied to the box the client asked for.
public struct VideoRate: Sendable, Equatable {
    /// Bits per second.
    public var bitrate: Int
    public var fps: Int
    /// 1, 0.75 or 0.5: multiplies the width and height of the requested box.
    public var scale: Double

    public init(bitrate: Int, fps: Int, scale: Double = 1) {
        self.bitrate = bitrate
        self.fps = fps
        self.scale = scale
    }
}

/// Decides the video bitrate, then the frame rate, then (last) the resolution, from what the
/// agent sees of its own sending (docs/M4-DESIGN.md §4.2).
///
/// A pure value with no clock: the session feeds it one `Sample` per interval (250 ms) with the
/// time since the stream started, and applies the `VideoRate` it returns. Video travels on
/// reliable streams, so congestion shows on the agent first: sends take longer, the `FrameGate`
/// fills, captures are refused. The client's own numbers (latency) are used when they arrive but
/// are not needed, which is why this works with a client that predates it.
///
/// The rules, in short:
/// - **Overuse** in an interval: too many captures refused, a send that took too long, the
///   client's latency well above its recent minimum, or too many retransmitted bytes.
/// - **Decrease** on overuse to 0.75 × what the link actually carried if the sender was busy
///   (so that is known), else to 0.75 × the target; then hold.
/// - **Increase** after a quiet second, but only while the encoder is using the target: fast
///   (`rampUp`) until the first overuse or the ceiling, slowly (`steady`) afterwards.
/// - **Recover** after a backoff: once overuse has stopped for two seconds, back to the last
///   rate that worked at the fast pace, whether or not the screen is moving. An outage or a
///   hiccup says nothing about the link once it is over.
/// - **Frame rate** halves when the bitrate is too low for the picture at full rate.
/// - **Resolution** steps down only at the minimum bitrate and the low frame rate, and only on
///   overuse while data is getting through (a dead link is not a slow one). It steps back up
///   after ten quiet seconds. Each step costs a keyframe.
public struct RateController: Sendable {
    public struct Limits: Sendable, Equatable {
        public var minBitrate: Int
        /// The ceiling: the least of the quality ceiling for this picture size, the client's own
        /// ceiling and the ceiling for the path (relay, cellular, Low Data Mode).
        public var maxBitrate: Int
        /// Where a new controller starts: on a first connect a cautious value, later the last good one.
        public var startBitrate: Int
        public var maxFps: Int
        /// Whether the resolution may step down at the floor.
        public var allowsScaleSteps: Bool
        /// Pixels in one picture of the stream at scale 1. The frame-rate rule works in bits per pixel.
        public var pixelCount: Int

        /// - Parameter startBitrate: `nil` starts at `min(maxBitrate, 4 Mbit/s)`.
        public init(
            minBitrate: Int = 400_000, maxBitrate: Int, startBitrate: Int? = nil, maxFps: Int = 60,
            allowsScaleSteps: Bool = true, pixelCount: Int
        ) {
            self.maxBitrate = max(maxBitrate, 1)
            self.minBitrate = min(max(minBitrate, 1), self.maxBitrate)
            self.startBitrate = min(max(startBitrate ?? Self.firstConnectBitrate, self.minBitrate), self.maxBitrate)
            self.maxFps = max(maxFps, 1)
            self.allowsScaleSteps = allowsScaleSteps
            self.pixelCount = max(pixelCount, 1)
        }

        public static let firstConnectBitrate = 4_000_000
    }

    /// What happened in one interval.
    public struct Sample: Sendable, Equatable {
        /// Since the stream started.
        public var time: Duration
        /// Video bytes whose send returned in the interval.
        public var sentBytes: Int
        /// Captures the source offered to the `FrameGate`, and how many of them it refused.
        public var framesOffered: Int
        public var framesRefused: Int
        public var framesDroppedByEncoder: Int
        /// Encoder output → send returned, worst in the interval (a send still out counts with its age).
        public var sendDelayMs: Double
        /// Capture-to-display latency from the client. Set only in the interval a `ClientStats` arrived.
        public var clientLatencyMs: Double?
        /// Round-trip time, from the client's stats or the transport. Raises the send-delay threshold.
        public var rttMs: Double?
        /// Retransmitted bytes as a share of bytes sent, when the transport reports it.
        public var retransmitFraction: Double?

        public init(
            time: Duration, sentBytes: Int = 0, framesOffered: Int = 0, framesRefused: Int = 0,
            framesDroppedByEncoder: Int = 0, sendDelayMs: Double = 0, clientLatencyMs: Double? = nil, rttMs: Double? = nil,
            retransmitFraction: Double? = nil
        ) {
            self.time = time
            self.sentBytes = sentBytes
            self.framesOffered = framesOffered
            self.framesRefused = framesRefused
            self.framesDroppedByEncoder = framesDroppedByEncoder
            self.sendDelayMs = sendDelayMs
            self.clientLatencyMs = clientLatencyMs
            self.rttMs = rttMs
            self.retransmitFraction = retransmitFraction
        }
    }

    public enum State: String, Sendable {
        /// Growing fast: no overuse seen yet and the ceiling not reached.
        case rampUp
        case steady
        /// Decreased a moment ago; no increase yet.
        case backoff
        /// At the minimum bitrate.
        case floor
    }

    /// The constants of the rules. Data, so tests and tuning on real links can change them.
    public struct Tuning: Sendable, Equatable {
        /// Overuse: more than this share of offered captures refused, with at least `minFramesOffered` offered.
        public var refusedShare = 0.15
        public var minFramesOffered = 4
        /// Overuse: a send delay above `max(sendDelayFrames` frame intervals, `minSendDelayMs)`
        /// plus `sendDelayRttShare` × the round-trip time, when that is known: the first large
        /// frame after a still screen needs a round trip to get through an idle connection, and
        /// that says nothing about the link's rate.
        public var sendDelayFrames = 2.0
        public var minSendDelayMs = 40.0
        public var sendDelayRttShare = 1.0
        /// Overuse: client latency more than `max(latencyRiseMs, latencyRiseShare × minimum)` above
        /// its minimum over `latencyWindow`.
        public var latencyRiseMs = 60.0
        public var latencyRiseShare = 0.5
        public var latencyWindow: Duration = .seconds(20)
        /// Overuse: more than this share of bytes retransmitted.
        public var retransmitShare = 0.05

        /// Decrease to this share of what the link carried over the last second, or of the target
        /// when the last second does not say what the link can carry.
        public var decreaseFactor = 0.75
        /// What was delivered counts as the link's rate only if it is at least this share of the
        /// target (the sender was busy), or captures were refused (then it counts as at least this
        /// share). A slow send on a still screen, where a fraction of the target was sent, cuts
        /// from the target: one such hiccup must not throw the bitrate to the floor.
        public var deliveredFloorShare = 0.5
        /// After a decrease: no further decrease for this long (the encoder needs about 0.5 s to follow)…
        public var decreaseHoldOff: Duration = .milliseconds(1500)
        /// …and no increase for this long.
        public var increaseHoldOff: Duration = .seconds(4)

        /// Increase only after this long without overuse, at most once per `increaseInterval`,
        /// and only if the link carried at least `usedShare` of the target (otherwise growing is blind).
        public var quietBeforeIncrease: Duration = .seconds(1)
        public var increaseInterval: Duration = .seconds(1)
        public var usedShare = 0.7
        public var rampUpFactor = 1.25
        public var steadyFactor = 1.08

        /// Below this many bits per pixel per frame at the full frame rate, the rate drops to
        /// `lowFps`; above twice this for `fullFpsAfter`, it returns.
        public var lowFpsBitsPerPixel = 0.012
        public var lowFps = 30
        public var fullFpsAfter: Duration = .seconds(5)

        /// Resolution steps, largest first.
        public var scaleSteps = [1, 0.75, 0.5]
        /// Step down after overuse has lasted this long at the floor (gaps up to `overuseGap` allowed)…
        public var scaleDownAfter: Duration = .seconds(5)
        public var overuseGap: Duration = .seconds(2)
        /// …counting only overuse while the link delivered at least this share of the target over
        /// the last second. With nothing getting through, a smaller picture would not either.
        public var flowingShare = 0.25
        /// Step back up after this long without overuse…
        public var scaleUpAfter: Duration = .seconds(10)
        /// …or this long, if the last step up was followed by overuse within `scaleUpProbation`.
        public var scaleUpAfterFailure: Duration = .seconds(30)
        public var scaleUpProbation: Duration = .seconds(10)

        /// After a backoff, this long without overuse starts the way back to the last good rate,
        /// by `rampUpFactor` per `increaseInterval`, without the `usedShare` rule.
        public var recoverAfter: Duration = .seconds(2)
        /// A decrease this soon after an increase blames the increase: the rate before it was the good one.
        /// (Only while data is flowing, as for the resolution.)
        public var probeBlame: Duration = .seconds(3)
        /// After an increase was blamed, the rate stays at the good one for this long before the
        /// next probe above it, so a link at its limit is not pushed over every few seconds.
        public var probePause: Duration = .seconds(10)

        /// A keyframe is many frames' worth of bytes and looks like overuse on a slow link:
        /// nothing is judged for this long after one is expected (stream start, resolution step).
        public var keyframeGrace: Duration = .seconds(2)

        public init() {}
    }

    public private(set) var limits: Limits
    public var tuning: Tuning
    public private(set) var rate: VideoRate
    public private(set) var state: State
    /// Why the rate last changed: `"gate 31% refused"`, `"latency +140 ms"`, `"probe"`, …
    public private(set) var lastReason: String

    private var sent: [(time: Duration, bytes: Int)] = []
    private var latencies: [(time: Duration, ms: Double)] = []
    private var lastSampleAt: Duration = .zero
    private var lastOveruseAt: Duration?
    private var lastDecreaseAt: Duration?
    private var lastIncreaseAt: Duration?
    private var graceUntil: Duration
    private var leftRampUp = false
    /// Since when the bitrate has been enough for the full frame rate.
    private var fullFpsSince: Duration?
    /// Since when there has been overuse at the floor.
    private var floorOveruseSince: Duration?
    private var previousOveruseAt: Duration?
    private var lastScaleChangeAt: Duration = .zero
    /// The rate to go back to after the current run of decreases: the last one that worked.
    private var recoverTo: Int?
    /// The bitrate before the last increase.
    private var lastIncreaseFrom: Int?
    private var noProbeBefore: Duration?
    private var lastScaleUpAt: Duration?
    /// The last step up in resolution was followed by overuse: the next one waits longer.
    private var scaleUpFailed = false

    public init(limits: Limits, tuning: Tuning = Tuning()) {
        self.limits = limits
        self.tuning = tuning
        graceUntil = tuning.keyframeGrace
        rate = VideoRate(bitrate: limits.startBitrate, fps: limits.maxFps, scale: 1)
        state = .rampUp
        lastReason = "start"
        if limits.maxFps > tuning.lowFps, bitsPerPixel < tuning.lowFpsBitsPerPixel { rate.fps = tuning.lowFps }
        leftRampUp = rate.bitrate >= limits.maxBitrate
        state = currentState(at: .zero)
    }

    /// New ceilings or a new picture size (the path changed, the client sent a ceiling or asked
    /// for another box). Clamps at once. A changed `pixelCount` means the stream restarted with a
    /// keyframe, so nothing is judged for `Tuning.keyframeGrace`.
    /// - Returns: The new rate if it changed.
    public mutating func setLimits(_ limits: Limits) -> VideoRate? {
        guard limits != self.limits else { return nil }
        let before = rate
        let sizeChanged = limits.pixelCount != self.limits.pixelCount
        self.limits = limits
        if rate.bitrate > limits.maxBitrate || rate.bitrate < limits.minBitrate {
            rate.bitrate = min(max(rate.bitrate, limits.minBitrate), limits.maxBitrate)
        }
        if rate.bitrate >= limits.maxBitrate { leftRampUp = true }
        if !limits.allowsScaleSteps { rate.scale = 1 }
        if sizeChanged {
            // The client asked for another box: a restart with a keyframe. The scale stays, it
            // multiplies whatever box the client asks for.
            floorOveruseSince = nil
            lastScaleChangeAt = lastSampleAt
            graceUntil = lastSampleAt + tuning.keyframeGrace
        }
        if rate.fps > limits.maxFps || limits.maxFps <= tuning.lowFps { rate.fps = limits.maxFps }
        applyFrameRateRule(at: lastSampleAt, immediate: sizeChanged)
        if rate != before { lastReason = "limits" }
        state = currentState(at: lastSampleAt)
        return rate == before ? nil : rate
    }

    /// The next frame will be a keyframe the controller did not cause (the client asked for one):
    /// what it does to the link is not held against the bitrate.
    public mutating func keyframeExpected(at time: Duration) {
        graceUntil = max(graceUntil, time + tuning.keyframeGrace)
    }

    /// Feeds one interval.
    /// - Returns: The new rate if it changed; `nil` keeps the current one.
    public mutating func update(_ sample: Sample) -> VideoRate? {
        let before = rate
        let now = sample.time
        lastSampleAt = now
        sent.append((now, sample.sentBytes))
        sent.removeAll { now - $0.time >= .seconds(1) }
        if let latency = sample.clientLatencyMs {
            latencies.append((now, latency))
            latencies.removeAll { now - $0.time > tuning.latencyWindow }
        }

        if now >= graceUntil {
            if let overuse = overuse(in: sample) {
                lastOveruseAt = now
                leftRampUp = true
                if let lastScaleUpAt, now - lastScaleUpAt < tuning.scaleUpProbation { scaleUpFailed = true }
                decrease(at: now, reason: overuse.reason, gateRefused: overuse.gateRefused)
                stepScaleDownIfStuck(at: now)
            } else {
                increase(at: now, sample: sample)
                stepScaleUpIfQuiet(at: now)
            }
        }
        applyFrameRateRule(at: now, immediate: false)
        state = currentState(at: now)
        return rate == before ? nil : rate
    }

    // MARK: Rules

    /// Bits per pixel per frame the current bitrate gives at the full frame rate.
    private var bitsPerPixel: Double {
        Double(rate.bitrate) / (Double(limits.pixelCount) * rate.scale * rate.scale * Double(limits.maxFps))
    }

    private var lowestFps: Int { min(limits.maxFps, tuning.lowFps) }

    /// What the link carried over the last second, in bits per second.
    private func delivered(at now: Duration) -> Double {
        // Early in a stream there is less than a second to average over.
        let span = min(max(now.seconds, 0.25), 1)
        return Double(sent.reduce(0) { $0 + $1.bytes }) * 8 / span
    }

    /// - Returns: Why, and whether captures were refused (the pipeline was certainly backed up).
    /// The link carried a real share of the target over the last second: it is slow, not gone.
    private func isFlowing(at now: Duration) -> Bool {
        delivered(at: now) >= tuning.flowingShare * Double(rate.bitrate)
    }

    private func overuse(in sample: Sample) -> (reason: String, gateRefused: Bool)? {
        if let reason = gateOveruse(in: sample) { return (reason, true) }
        if let reason = otherOveruse(in: sample) { return (reason, false) }
        return nil
    }

    private func gateOveruse(in sample: Sample) -> String? {
        if sample.framesOffered >= tuning.minFramesOffered {
            let share = Double(sample.framesRefused) / Double(sample.framesOffered)
            if share > tuning.refusedShare { return "gate \(Int((share * 100).rounded()))% refused" }
        }
        return nil
    }

    private func otherOveruse(in sample: Sample) -> String? {
        let delayLimit =
            max(tuning.sendDelayFrames * 1000 / Double(rate.fps), tuning.minSendDelayMs)
            + tuning.sendDelayRttShare * max(sample.rttMs ?? 0, 0)
        if sample.sendDelayMs > delayLimit { return "send delay \(Int(sample.sendDelayMs.rounded())) ms" }
        if let latency = sample.clientLatencyMs, let minimum = latencies.map(\.ms).min() {
            let rise = latency - minimum
            if rise > max(tuning.latencyRiseMs, tuning.latencyRiseShare * minimum) {
                return "latency +\(Int(rise.rounded())) ms"
            }
        }
        if let retransmit = sample.retransmitFraction, retransmit > tuning.retransmitShare {
            return "retransmit \(Int((retransmit * 100).rounded()))%"
        }
        return nil
    }

    private mutating func decrease(at now: Duration, reason: String, gateRefused: Bool) {
        guard rate.bitrate > limits.minBitrate else { return }
        if let lastDecreaseAt, now - lastDecreaseAt < tuning.decreaseHoldOff { return }
        // The rate to come back to when this is over: what ran before this run of decreases, or
        // before the probe that set it off. A decrease during the way back lowers it the same way.
        // Only with data getting through: a link that just went away was not pushed over by a probe.
        if let lastIncreaseAt, now - lastIncreaseAt < tuning.probeBlame, let lastIncreaseFrom, isFlowing(at: now) {
            recoverTo = min(recoverTo ?? lastIncreaseFrom, lastIncreaseFrom)
            noProbeBefore = now + tuning.probePause
        } else if recoverTo == nil {
            recoverTo = rate.bitrate
        }
        let target = Double(rate.bitrate)
        // What was delivered is the link's rate only if the link was what held the sender back.
        let delivered = delivered(at: now)
        let busy = tuning.deliveredFloorShare * target
        let carried = gateRefused ? min(target, max(delivered, busy)) : (delivered >= busy ? min(target, delivered) : target)
        rate.bitrate = max(limits.minBitrate, Int(tuning.decreaseFactor * carried))
        lastDecreaseAt = now
        lastReason = reason
    }

    private mutating func increase(at now: Duration, sample: Sample) {
        if let good = recoverTo, rate.bitrate >= min(good, limits.maxBitrate) { recoverTo = nil }
        guard rate.bitrate < limits.maxBitrate else { return }
        if let lastIncreaseAt, now - lastIncreaseAt < tuning.increaseInterval { return }
        if let good = recoverTo {
            // The way back to a rate that worked needs no proof that the encoder uses the target:
            // a still screen after an outage would otherwise stay at the floor.
            if let lastOveruseAt, now - lastOveruseAt < tuning.recoverAfter { return }
            lastIncreaseFrom = rate.bitrate
            rate.bitrate = min(limits.maxBitrate, good, max(Int(Double(rate.bitrate) * tuning.rampUpFactor), rate.bitrate + 1))
            lastIncreaseAt = now
            lastReason = "recover"
            if rate.bitrate >= min(good, limits.maxBitrate) { recoverTo = nil }
            return
        }
        if let lastDecreaseAt, now - lastDecreaseAt < tuning.increaseHoldOff { return }
        if let lastOveruseAt, now - lastOveruseAt < tuning.quietBeforeIncrease { return }
        if let noProbeBefore, now < noProbeBefore { return }
        // A still screen sends almost nothing whatever the target is: nothing was learned about
        // the link, so the target stays. An encoder that drops frames is using all it was given.
        guard delivered(at: now) >= tuning.usedShare * Double(rate.bitrate) || sample.framesDroppedByEncoder > 0 else { return }
        let factor = leftRampUp ? tuning.steadyFactor : tuning.rampUpFactor
        lastIncreaseFrom = rate.bitrate
        rate.bitrate = min(limits.maxBitrate, Int(Double(rate.bitrate) * factor))
        lastIncreaseAt = now
        lastReason = rate.bitrate >= limits.maxBitrate ? "ceiling" : "probe"
        if rate.bitrate >= limits.maxBitrate { leftRampUp = true }
    }

    /// - Parameter immediate: Go back to the full rate without the waiting time (a new picture size).
    private mutating func applyFrameRateRule(at now: Duration, immediate: Bool) {
        guard limits.maxFps > tuning.lowFps else {
            rate.fps = limits.maxFps
            return
        }
        let bits = bitsPerPixel
        if rate.fps > tuning.lowFps {
            fullFpsSince = nil
            if bits < tuning.lowFpsBitsPerPixel {
                rate.fps = tuning.lowFps
                lastReason = "fps \(tuning.lowFps): \(Self.thousandths(bits)) bit/px"
            }
        } else if bits > 2 * tuning.lowFpsBitsPerPixel {
            let since = fullFpsSince ?? now
            fullFpsSince = since
            if immediate || now - since >= tuning.fullFpsAfter {
                rate.fps = limits.maxFps
                fullFpsSince = nil
                lastReason = "fps \(limits.maxFps): \(Self.thousandths(bits)) bit/px"
            }
        } else {
            fullFpsSince = nil
        }
    }

    private mutating func stepScaleDownIfStuck(at now: Duration) {
        // A link that delivers nothing is gone, not slow: fewer pixels would not get through
        // either, and when it comes back it is as good as before.
        guard isFlowing(at: now) else { return }
        // Whether the trouble is continuous is decided by the overuse before this one.
        let continuous = previousOveruseAt.map { now - $0 <= tuning.overuseGap } ?? false
        previousOveruseAt = now
        guard limits.allowsScaleSteps, rate.bitrate <= limits.minBitrate, rate.fps <= lowestFps else {
            floorOveruseSince = nil
            return
        }
        guard let since = floorOveruseSince, continuous else {
            floorOveruseSince = now
            return
        }
        guard now - since >= tuning.scaleDownAfter, let index = tuning.scaleSteps.firstIndex(of: rate.scale),
            index + 1 < tuning.scaleSteps.count
        else { return }
        changeScale(to: tuning.scaleSteps[index + 1], at: now)
    }

    private mutating func stepScaleUpIfQuiet(at now: Duration) {
        guard let index = tuning.scaleSteps.firstIndex(of: rate.scale), index > 0 else { return }
        let quietSince = max(lastOveruseAt ?? .zero, lastScaleChangeAt)
        guard now - quietSince >= (scaleUpFailed ? tuning.scaleUpAfterFailure : tuning.scaleUpAfter) else { return }
        changeScale(to: tuning.scaleSteps[index - 1], at: now)
        lastScaleUpAt = now
        scaleUpFailed = false
    }

    private mutating func changeScale(to scale: Double, at now: Duration) {
        rate.scale = scale
        lastScaleChangeAt = now
        floorOveruseSince = nil
        previousOveruseAt = nil
        // The new size starts with a keyframe.
        graceUntil = now + tuning.keyframeGrace
        lastReason = "scale \(scale)"
    }

    private func currentState(at now: Duration) -> State {
        if rate.bitrate <= limits.minBitrate, limits.minBitrate < limits.maxBitrate { return .floor }
        // On the way back to the last good rate.
        if recoverTo != nil, let lastIncreaseAt, let lastDecreaseAt, lastIncreaseAt > lastDecreaseAt { return .rampUp }
        if let lastDecreaseAt, now - lastDecreaseAt < tuning.increaseHoldOff { return .backoff }
        return leftRampUp ? .steady : .rampUp
    }

    private static func thousandths(_ value: Double) -> String {
        let scaled = Int((value * 1000).rounded())
        let digits = String(scaled % 1000)
        return "\(scaled / 1000).\(String(repeating: "0", count: 3 - digits.count))\(digits)"
    }
}

extension Duration {
    fileprivate var seconds: Double {
        Double(components.seconds) + Double(components.attoseconds) / 1e18
    }
}
