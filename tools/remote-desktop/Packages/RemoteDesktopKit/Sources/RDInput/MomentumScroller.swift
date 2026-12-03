import Foundation

/// Scroll momentum, generated on the client: after the fingers lift, scrolling coasts and decays.
/// Because it runs on the phone, it stops by itself if the phone goes away, and a touch stops it
/// with no extra message.
///
/// Use: `reset(time:)` when a pan starts, `track` for each finger delta, `begin(time:)` at lift,
/// then `tick(time:)` every display frame while `isActive`.
public struct MomentumScroller: Sendable {
    public struct Configuration: Sendable, Equatable {
        /// Velocity is multiplied by this every millisecond (UIScrollView's normal rate is 0.998).
        public var decayPerMillisecond: Double
        /// Coasting ends when the speed falls below this, in points per second.
        public var stopSpeed: Double
        /// A release slower than this, in points per second, does not coast at all.
        public var startSpeed: Double
        /// The release velocity is measured over this much time before the lift.
        public var velocityWindow: TimeInterval

        public init(
            decayPerMillisecond: Double = 0.998, stopSpeed: Double = 20, startSpeed: Double = 60,
            velocityWindow: TimeInterval = 0.1
        ) {
            self.decayPerMillisecond = decayPerMillisecond
            self.stopSpeed = stopSpeed
            self.startSpeed = startSpeed
            self.velocityWindow = velocityWindow
        }
    }

    public var configuration: Configuration

    private struct Sample {
        var time: TimeInterval
        var x: Double
        var y: Double
    }

    /// Cumulative finger travel since `reset`.
    private var samples: [Sample] = []
    private var startTime: TimeInterval = 0
    private var startVelocity: (dx: Double, dy: Double) = (0, 0)
    private var emitted: (x: Double, y: Double) = (0, 0)
    public private(set) var isActive = false

    public init(configuration: Configuration = .init()) {
        self.configuration = configuration
    }

    /// A pan is starting at `time`. Stops any coasting.
    public mutating func reset(time: TimeInterval) {
        isActive = false
        samples = [Sample(time: time, x: 0, y: 0)]
    }

    /// The pan moved by this much (already in output units and direction).
    public mutating func track(dx: Double, dy: Double, time: TimeInterval) {
        let last = samples.last ?? Sample(time: time, x: 0, y: 0)
        samples.append(Sample(time: time, x: last.x + dx, y: last.y + dy))
        // Far more than the velocity window ever needs.
        if samples.count > 64 { samples.removeFirst(32) }
    }

    /// The velocity, in units per second, over the window that ends at `time`. Zero if the finger
    /// had already stopped.
    public func velocity(at time: TimeInterval) -> (dx: Double, dy: Double) {
        guard let last = samples.last, samples.count >= 2, time - last.time <= configuration.velocityWindow else {
            return (0, 0)
        }
        let windowStart = time - configuration.velocityWindow
        // Measure from the oldest sample inside the window; with only one inside, from the one before it.
        var index = samples.firstIndex { $0.time >= windowStart } ?? (samples.count - 1)
        if index == samples.count - 1 { index = samples.count - 2 }
        let reference = samples[index]
        let span = max(time - reference.time, 1.0 / 240)
        return ((last.x - reference.x) / span, (last.y - reference.y) / span)
    }

    /// The fingers lifted at `time`.
    /// - Returns: True if coasting started; then call `tick` until `isActive` is false.
    public mutating func begin(time: TimeInterval) -> Bool {
        let velocity = velocity(at: time)
        samples.removeAll(keepingCapacity: true)
        guard (velocity.dx * velocity.dx + velocity.dy * velocity.dy).squareRoot() >= configuration.startSpeed,
            configuration.decayPerMillisecond > 0, configuration.decayPerMillisecond < 1
        else {
            isActive = false
            return false
        }
        startVelocity = velocity
        startTime = time
        emitted = (0, 0)
        isActive = true
        return true
    }

    /// - Returns: How far to scroll since the previous tick, or `nil` when coasting has finished
    ///   (or was not active).
    public mutating func tick(time: TimeInterval) -> (dx: Double, dy: Double)? {
        guard isActive else { return nil }
        let ms = max(time - startTime, 0) * 1000
        let decay = pow(configuration.decayPerMillisecond, ms)
        let speed = (startVelocity.dx * startVelocity.dx + startVelocity.dy * startVelocity.dy).squareRoot() * decay
        guard speed >= configuration.stopSpeed else {
            isActive = false
            return nil
        }
        // Distance is the integral of v0 · d^t: v0 · (d^t − 1) / ln d, with v0 per millisecond.
        let travel = (decay - 1) / log(configuration.decayPerMillisecond) / 1000
        let position = (x: startVelocity.dx * travel, y: startVelocity.dy * travel)
        defer { emitted = position }
        return (position.x - emitted.x, position.y - emitted.y)
    }

    /// Stops coasting (a new touch arrived).
    public mutating func stop() {
        isActive = false
        samples.removeAll(keepingCapacity: true)
    }
}
