import Foundation

/// The pointer acceleration curve for trackpad mode: slow finger motion is slightly under 1:1 for
/// precision, fast motion is multiplied so a quick swipe crosses the Mac's display.
///
/// `gain(speed) = sensitivity · min(maxGain, baseGain + slope · (speed / referenceSpeed)^exponent)`,
/// with speed in finger points per second. The constants are starting points to tune on a device.
public struct PointerAcceleration: Sendable, Equatable {
    public var sensitivity: Double
    public var baseGain: Double
    public var slope: Double
    public var referenceSpeed: Double
    public var exponent: Double
    public var maxGain: Double

    public init(
        sensitivity: Double = 1, baseGain: Double = 0.75, slope: Double = 1.6, referenceSpeed: Double = 400,
        exponent: Double = 1.4, maxGain: Double = 4
    ) {
        self.sensitivity = sensitivity
        self.baseGain = baseGain
        self.slope = slope
        self.referenceSpeed = referenceSpeed
        self.exponent = exponent
        self.maxGain = maxGain
    }

    /// The multiplier for a finger moving at `speed` points per second. The sign of `speed` is ignored.
    public func gain(speed: Double) -> Double {
        let magnitude = speed.isFinite ? abs(speed) : 0
        guard referenceSpeed > 0 else { return sensitivity * baseGain }
        return sensitivity * min(maxGain, baseGain + slope * pow(magnitude / referenceSpeed, exponent))
    }
}

/// The finger's speed averaged over the last three samples, so one noisy sample doesn't jerk the gain.
struct SpeedSmoother: Sendable {
    private var recent: [Double] = []
    private var lastTime: TimeInterval?

    mutating func reset(time: TimeInterval) {
        recent.removeAll(keepingCapacity: true)
        lastTime = time
    }

    /// - Returns: The smoothed speed in points per second after a move of `distance` at `time`.
    mutating func add(distance: Double, time: TimeInterval) -> Double {
        let elapsed = lastTime.map { time - $0 } ?? 0
        lastTime = time
        // A long pause is a new stroke; a zero or negative step (coalesced samples) gets a nominal frame.
        if elapsed > 0.1 { recent.removeAll(keepingCapacity: true) }
        let dt = elapsed > 0.001 ? min(elapsed, 0.1) : 1.0 / 120
        recent.append(distance / dt)
        if recent.count > 3 { recent.removeFirst(recent.count - 3) }
        return recent.reduce(0, +) / Double(recent.count)
    }
}
