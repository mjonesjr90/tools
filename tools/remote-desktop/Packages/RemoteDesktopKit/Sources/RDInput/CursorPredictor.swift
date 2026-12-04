import CoreGraphics
import RDProtocol

/// Where the Mac's pointer is going to be, for a viewer that draws the pointer itself
/// (docs/M4-DESIGN.md §5.1).
///
/// The agent reports the pointer's position together with the `seq` of the last input event it
/// applied. Relative moves are sent in Mac points, already accelerated, so the position after
/// the events still on their way can be computed exactly: the last report, plus every move the
/// agent has not acknowledged yet. Pure; the times are passed in.
public struct CursorPredictor: Sendable {
    public typealias Instant = ContinuousClock.Instant

    private enum Move {
        case relative(dx: Double, dy: Double)
        /// Normalized 0…1 on the streamed display.
        case absolute(x: Double, y: Double)
    }

    /// More unacknowledged moves than this, or one waiting longer than `staleAfter`, and the
    /// prediction falls back to the report: something is wrong with the bookkeeping or the link.
    public static let maxPending = 512
    public static let staleAfter: Duration = .seconds(1)

    private var pending: [(seq: UInt32, move: Move, at: Instant)] = []
    private var report: CursorReport?
    private var pointSize: CGSize?

    public init() {}

    /// The streamed display's size in Mac points (`VideoConfig.displayWidthPoints` /
    /// `displayHeightPoints`). Without it (`nil`: an agent that does not say) relative moves
    /// cannot be predicted and the position follows the reports.
    public mutating func setDisplay(pointSize: CGSize?) {
        if let pointSize, pointSize.width > 0, pointSize.height > 0 {
            self.pointSize = pointSize
        } else {
            self.pointSize = nil
        }
    }

    /// An event was given its `seq` and is on its way. Call for every event; only moves are kept.
    public mutating func sent(seq: UInt32, _ event: InputEvent, at now: Instant = .now) {
        let move: Move
        switch event {
        case .moveRelative(let dx, let dy):
            guard dx.isFinite, dy.isFinite else { return }
            move = .relative(dx: Double(dx), dy: Double(dy))
        case .moveAbsolute(_, let x, let y):
            move = .absolute(x: Double(x) / 65535, y: Double(y) / 65535)
        default:
            return
        }
        dropStale(now: now)
        if pending.count >= Self.maxPending { pending.removeAll(keepingCapacity: true) }
        pending.append((seq, move, now))
    }

    public mutating func received(_ report: CursorReport, at now: Instant = .now) {
        self.report = report
        // Sequence numbers wrap; "after" is within half the number space.
        pending.removeAll { Int32(bitPattern: $0.seq &- report.ackSeq) <= 0 }
        dropStale(now: now)
    }

    /// Forgets the reports and the moves: a new input stream starts counting from 1 again.
    public mutating func reset() {
        pending.removeAll(keepingCapacity: true)
        report = nil
    }

    /// Normalized 0…1 on the streamed display, clamped. `nil` before the first report, and while
    /// the pointer is on another display with no touch on its way to bring it back.
    public var position: (x: Double, y: Double)? { position(adding: []) }

    /// `position` with events that have no `seq` yet (still merging in the `InputOutbox`) applied on top.
    public func position(adding waiting: [InputEvent]) -> (x: Double, y: Double)? {
        guard let report else { return nil }
        var point: (x: Double, y: Double)? =
            report.onStreamedDisplay ? (Double(report.x) / 65535, Double(report.y) / 65535) : nil
        func apply(_ move: Move) {
            switch move {
            case .absolute(let x, let y):
                point = (x, y)
            case .relative(let dx, let dy):
                guard let pointSize, let current = point else { return }
                // The Mac stops the pointer at the display's edge after every move.
                point = (
                    min(max(current.x + dx / pointSize.width, 0), 1), min(max(current.y + dy / pointSize.height, 0), 1)
                )
            }
        }
        for item in pending { apply(item.move) }
        for event in waiting {
            switch event {
            case .moveRelative(let dx, let dy) where dx.isFinite && dy.isFinite: apply(.relative(dx: Double(dx), dy: Double(dy)))
            case .moveAbsolute(_, let x, let y): apply(.absolute(x: Double(x) / 65535, y: Double(y) / 65535))
            default: break
            }
        }
        return point.map { (min(max($0.x, 0), 1), min(max($0.y, 0), 1)) }
    }

    /// The Mac shows a pointer and it is on the streamed display, as of the last report.
    public var isVisible: Bool { report.map { $0.visible && $0.onStreamedDisplay } ?? false }

    /// The shape named by the last report; 0 (the arrow) before the first.
    public var shapeID: UInt16 { report?.shapeID ?? 0 }

    /// How many moves the agent has not acknowledged.
    public var pendingCount: Int { pending.count }

    private mutating func dropStale(now: Instant) {
        if let oldest = pending.first, now - oldest.at > Self.staleAfter { pending.removeAll(keepingCapacity: true) }
    }
}
