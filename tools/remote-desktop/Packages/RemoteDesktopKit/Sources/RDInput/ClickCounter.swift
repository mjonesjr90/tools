import CoreGraphics
import Foundation

/// Counts clicks on the client, where finger timing is real: a click that starts soon after the
/// previous one, and near it, is a double (then triple) click.
public struct ClickCounter: Sendable, Equatable {
    /// The Mac's double-click interval. Replace with `InputStatus.doubleClickMs` when the agent reports it.
    public var interval: TimeInterval
    /// How far apart two clicks may be and still count together.
    public var maxDistance: CGFloat
    public var maxCount: UInt8

    private var lastTime: TimeInterval?
    private var lastPoint: CGPoint = .zero
    private var count: UInt8 = 0

    public init(interval: TimeInterval = 0.5, maxDistance: CGFloat = 8, maxCount: UInt8 = 3) {
        self.interval = interval
        self.maxDistance = maxDistance
        self.maxCount = max(maxCount, 1)
    }

    /// Registers a click starting at `point` and returns its click count (1, 2 or 3).
    public mutating func click(at point: CGPoint, time: TimeInterval) -> UInt8 {
        let dx = point.x - lastPoint.x
        let dy = point.y - lastPoint.y
        if let lastTime, time - lastTime <= interval, time >= lastTime,
            (dx * dx + dy * dy).squareRoot() <= maxDistance
        {
            count = min(count + 1, maxCount)
        } else {
            count = 1
        }
        lastTime = time
        lastPoint = point
        return count
    }

    public mutating func reset() {
        lastTime = nil
        count = 0
    }
}
