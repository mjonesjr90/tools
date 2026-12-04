import CoreGraphics
import Foundation
import RDProtocol

/// Direct-touch mode: the picture is the Mac's screen, and a finger acts where it lands.
///
/// | Gesture | Result |
/// |---|---|
/// | Tap | Move there, left click (a second tap nearby is a double click). |
/// | One-finger pan | Move to where it started, then scroll with momentum. |
/// | Long press, then move | Left drag from the press point. |
/// | Long press, lift | Right click. |
/// | Two-finger tap / pan | Right click / scroll. |
/// | Pinch (with `pinchEnabled`) | `TrackpadOutput.pinch`; nothing is sent to the Mac. |
///
/// Same shape as `TrackpadInterpreter`: feed it every touch phase and tick it while `needsTicks`.
/// Touches that land outside the picture are ignored. Keep `viewport` and `epoch` current.
public struct DirectTouchInterpreter: Sendable {
    public var configuration: TrackpadConfiguration {
        didSet { applyConfiguration() }
    }
    /// Where the picture is in the touch surface. Set it whenever the layout or the video size changes.
    public var viewport: ViewportMapping
    /// The `VideoConfig.epoch` on screen, stamped on every absolute move.
    public var epoch: UInt8
    /// Mac points scrolled per view point of finger travel, before `configuration.scrollScale`.
    /// 1 is a good default; set it to (display width in points ÷ `viewport.pictureRect.width`) to
    /// make content track the finger exactly.
    public var scrollPointsPerViewPoint: Double = 1

    private enum Mode { case idle, oneFinger, twoFingers, ignored }
    private enum Phase { case pending, scrolling, longPressed, dragging }

    private var touches: [Int: TrackedTouch] = [:]
    private var mode = Mode.idle
    private var phase = Phase.pending
    private var sessionStart: TimeInterval = 0
    private var anchor: CGPoint = .zero
    private var lastPoint: CGPoint = .zero
    private var longPressDeadline: TimeInterval?
    private var twoFingerTapPossible = false
    private var scroll = ScrollTracker()
    private var pinch = PinchTracker()
    private var clicks = ClickCounter()

    public init(viewport: ViewportMapping = .init(), epoch: UInt8 = 0, configuration: TrackpadConfiguration = .init()) {
        self.viewport = viewport
        self.epoch = epoch
        self.configuration = configuration
        applyConfiguration()
    }

    public var needsTicks: Bool { longPressDeadline != nil || scroll.isCoasting }

    /// True while a drag holds the left button down.
    public var isDragging: Bool { mode == .oneFinger && phase == .dragging }

    /// True while two fingers are pinching.
    public var isPinching: Bool { pinch.isPinching }

    // MARK: Touch phases

    public mutating func began(_ samples: [TouchSample]) -> [TrackpadOutput] {
        guard let time = samples.map(\.time).max() else { return [] }
        var out: [TrackpadOutput] = []
        scroll.stopCoasting(into: &out)
        let wasEmpty = touches.isEmpty
        for sample in samples { touches[sample.id] = TrackedTouch(sample) }
        if wasEmpty { sessionStart = time }

        let inside = samples.allSatisfy { viewport.normalized(fromView: $0.location) != nil }
        switch (wasEmpty ? Mode.idle : mode, touches.count) {
        case (.idle, 1) where inside:
            mode = .oneFinger
            phase = .pending
            anchor = samples[0].location
            lastPoint = anchor
            longPressDeadline = time + configuration.longPressDelay
        case (.idle, 2) where inside, (.oneFinger, 2) where inside && phase == .pending:
            mode = .twoFingers
            longPressDeadline = nil
            twoFingerTapPossible = true
            anchor = currentCentroid()
            lastPoint = anchor
            pinch.begin(touches)
        default:
            enterIgnored(time: time, into: &out)
        }
        return out
    }

    public mutating func moved(_ samples: [TouchSample]) -> [TrackpadOutput] {
        var out: [TrackpadOutput] = []
        var time: TimeInterval = 0
        for sample in samples where touches[sample.id] != nil {
            touches[sample.id]?.move(to: sample.location)
            time = max(time, sample.time)
        }
        switch mode {
        case .oneFinger:
            guard let touch = touches.values.first else { break }
            switch phase {
            case .pending:
                guard touch.maxDistance > configuration.tapSlop else { break }
                if time >= (longPressDeadline ?? .infinity) {
                    // The tick that would have recognized the long press hasn't run yet.
                    longPressDeadline = nil
                    beginDrag(to: touch.location, into: &out)
                    break
                }
                longPressDeadline = nil
                phase = .scrolling
                moveTo(anchor, into: &out)
                lastPoint = touch.location
                scroll.begin(time: time, into: &out)
            case .scrolling:
                pan(to: touch.location, time: time, into: &out)
            case .longPressed:
                guard touch.maxDistance > configuration.moveSlop else { break }
                beginDrag(to: touch.location, into: &out)
            case .dragging:
                moveTo(touch.location, clamped: true, into: &out)
            }
        case .twoFingers:
            guard touches.count == 2 else { break }
            let now = currentCentroid()
            if pinch.isPinching {
                pinch.update(touches, into: &out)
            } else if !scroll.isPanning {
                if touches.values.contains(where: { $0.maxDistance > configuration.tapSlop }) { twoFingerTapPossible = false }
                if configuration.pinchEnabled {
                    guard let decision = pinch.decision(touches, configuration: configuration) else { break }
                    twoFingerTapPossible = false
                    if decision == .pinch {
                        pinch.startPinching(touches, into: &out)
                        break
                    }
                } else {
                    guard hypot(now.x - anchor.x, now.y - anchor.y) > configuration.moveSlop else { break }
                }
                twoFingerTapPossible = false
                moveTo(anchor, into: &out)
                lastPoint = now
                scroll.begin(time: time, into: &out)
            } else {
                pan(to: now, time: time, into: &out)
            }
        case .idle, .ignored:
            break
        }
        return out
    }

    public mutating func ended(_ samples: [TouchSample]) -> [TrackpadOutput] {
        var out: [TrackpadOutput] = []
        var lifted: [TrackedTouch] = []
        var time: TimeInterval = 0
        for sample in samples {
            guard var touch = touches.removeValue(forKey: sample.id) else { continue }
            touch.move(to: sample.location)
            lifted.append(touch)
            time = max(time, sample.time)
        }
        guard !lifted.isEmpty else { return out }

        switch mode {
        case .oneFinger:
            mode = touches.isEmpty ? .idle : .ignored
            let longPressed = phase == .longPressed || (phase == .pending && time >= (longPressDeadline ?? .infinity))
            longPressDeadline = nil
            switch phase {
            case .pending, .longPressed:
                moveTo(anchor, into: &out)
                if longPressed {
                    out.append(.input(.button(.right, down: true, clickCount: 1)))
                    out.append(.input(.button(.right, down: false, clickCount: 1)))
                } else {
                    let count = clicks.click(at: anchor, time: time)
                    out.append(.input(.button(.left, down: true, clickCount: count)))
                    out.append(.input(.button(.left, down: false, clickCount: count)))
                }
                out.append(.haptic(.click))
            case .scrolling:
                scroll.end(time: time, coast: configuration.momentumEnabled, into: &out)
            case .dragging:
                out.append(.input(.button(.left, down: false, clickCount: 1)))
                out.append(.haptic(.dragEnd))
            }
            phase = .pending
        case .twoFingers:
            if pinch.isPinching {
                pinch.end(into: &out)
                mode = touches.isEmpty ? .idle : .ignored
            } else if scroll.isPanning {
                scroll.end(time: time, coast: configuration.momentumEnabled, into: &out)
                mode = touches.isEmpty ? .idle : .ignored
            } else if touches.isEmpty {
                mode = .idle
                if twoFingerTapPossible, lifted.allSatisfy({ $0.maxDistance <= configuration.tapSlop }),
                    time - sessionStart <= configuration.tapMaxDuration
                {
                    moveTo(anchor, into: &out)
                    out.append(.input(.button(.right, down: true, clickCount: 1)))
                    out.append(.input(.button(.right, down: false, clickCount: 1)))
                    out.append(.haptic(.click))
                }
            } else if lifted.contains(where: { $0.maxDistance > configuration.tapSlop }) {
                twoFingerTapPossible = false
            }
        case .ignored:
            if touches.isEmpty { mode = .idle }
        case .idle:
            break
        }
        return out
    }

    /// The system took the touches away. Releases anything held and forgets every touch.
    public mutating func cancelled(time: TimeInterval) -> [TrackpadOutput] {
        var out: [TrackpadOutput] = []
        scroll.end(time: time, coast: false, cancelled: true, into: &out)
        scroll.stopCoasting(into: &out)
        pinch.end(into: &out)
        if isDragging {
            out.append(.input(.button(.left, down: false, clickCount: 1)))
            out.append(.haptic(.dragEnd))
        }
        touches.removeAll()
        mode = .idle
        phase = .pending
        longPressDeadline = nil
        return out
    }

    /// Advances the timers. Call once per display frame while `needsTicks`.
    public mutating func tick(time: TimeInterval) -> [TrackpadOutput] {
        var out: [TrackpadOutput] = []
        if let deadline = longPressDeadline, time >= deadline {
            longPressDeadline = nil
            if mode == .oneFinger, phase == .pending {
                phase = .longPressed
                out.append(.haptic(.longPress))
            }
        }
        scroll.tick(time: time, into: &out)
        return out
    }

    // MARK: Pieces

    private mutating func applyConfiguration() {
        scroll.momentum.configuration = configuration.momentum
        clicks.interval = configuration.doubleClickInterval
        clicks.maxDistance = configuration.directDoubleTapDistance
    }

    private func currentCentroid() -> CGPoint {
        var x: CGFloat = 0
        var y: CGFloat = 0
        for touch in touches.values {
            x += touch.location.x
            y += touch.location.y
        }
        let count = CGFloat(max(touches.count, 1))
        return CGPoint(x: x / count, y: y / count)
    }

    private func moveTo(_ point: CGPoint, clamped: Bool = false, into out: inout [TrackpadOutput]) {
        // Anchors were inside the picture when they landed; clamping also covers a layout change since.
        guard let position = viewport.normalizedClamped(fromView: point) else { return }
        out.append(.input(.moveAbsolute(epoch: epoch, x: position.x, y: position.y)))
    }

    private mutating func beginDrag(to point: CGPoint, into out: inout [TrackpadOutput]) {
        phase = .dragging
        moveTo(anchor, into: &out)
        out.append(.input(.button(.left, down: true, clickCount: 1)))
        out.append(.haptic(.dragStart))
        moveTo(point, clamped: true, into: &out)
    }

    private mutating func pan(to point: CGPoint, time: TimeInterval, into out: inout [TrackpadOutput]) {
        scroll.pan(
            dx: point.x - lastPoint.x, dy: point.y - lastPoint.y, time: time, natural: configuration.naturalScrolling,
            scale: configuration.scrollScale * scrollPointsPerViewPoint, into: &out)
        lastPoint = point
    }

    private mutating func enterIgnored(time: TimeInterval, into out: inout [TrackpadOutput]) {
        scroll.end(time: time, coast: false, into: &out)
        pinch.end(into: &out)
        if isDragging {
            out.append(.input(.button(.left, down: false, clickCount: 1)))
            out.append(.haptic(.dragEnd))
        }
        longPressDeadline = nil
        phase = .pending
        mode = .ignored
    }
}
