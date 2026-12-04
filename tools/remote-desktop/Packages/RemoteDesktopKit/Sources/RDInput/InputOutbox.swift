import RDProtocol

/// Sits between the input UI and the input stream. Events wait here while a send is in flight;
/// consecutive events of the same continuous kind merge, so a slow link carries fewer, larger
/// moves instead of a growing backlog. Order across different kinds never changes, because only
/// the newest waiting event is ever merged into.
public struct InputOutbox: Sendable {
    private var pending: [InputEvent] = []
    /// The `seq` given to the last drained event (0 before the first). Sequence numbers count
    /// wire events from 1, after merging.
    public private(set) var lastSeq: UInt32 = 0

    public init() {}

    public var isEmpty: Bool { pending.isEmpty }
    public var count: Int { pending.count }
    /// What is waiting, in order, not numbered yet. For `CursorPredictor.position(adding:)`.
    public var waiting: [InputEvent] { pending }

    public mutating func enqueue(_ event: InputEvent) {
        if let last = pending.last, let merged = Self.merge(last, event) {
            pending[pending.count - 1] = merged
        } else {
            pending.append(event)
        }
    }

    /// Removes everything waiting and numbers it.
    public mutating func drain() -> [(seq: UInt32, event: InputEvent)] {
        var result: [(seq: UInt32, event: InputEvent)] = []
        result.reserveCapacity(pending.count)
        for event in pending {
            lastSeq &+= 1
            result.append((lastSeq, event))
        }
        pending.removeAll(keepingCapacity: true)
        return result
    }

    /// Drops everything waiting without sending it.
    public mutating func removeAll() {
        pending.removeAll(keepingCapacity: true)
    }

    static func merge(_ old: InputEvent, _ new: InputEvent) -> InputEvent? {
        switch (old, new) {
        case (.moveRelative(let dx1, let dy1), .moveRelative(let dx2, let dy2)):
            return .moveRelative(dx: dx1 + dx2, dy: dy1 + dy2)
        case (.moveAbsolute(let epoch1, _, _), .moveAbsolute(let epoch2, _, _)) where epoch1 == epoch2:
            return new
        case (.scroll(let dx1, let dy1, let phase1, let momentum1, let line1), .scroll(let dx2, let dy2, let phase2, let momentum2, let line2))
        where phase1 == phase2 && momentum1 == momentum2 && line1 == line2:
            let continuous = (phase1 == .changed && momentum1 == .none) || (phase1 == .none && momentum1 == .continue)
            guard continuous else { return nil }
            return .scroll(dx: dx1 + dx2, dy: dy1 + dy2, phase: phase1, momentum: momentum1, lineUnits: line1)
        default:
            return nil
        }
    }
}
