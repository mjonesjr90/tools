import CoreGraphics
import Foundation
import RDProtocol

/// One finger at one moment. `id` identifies the finger for as long as it stays down; `location`
/// is in the touch surface's points; `time` is any monotonic clock in seconds (`UITouch.timestamp`).
public struct TouchSample: Sendable, Equatable {
    public var id: Int
    public var location: CGPoint
    public var time: TimeInterval

    public init(id: Int, location: CGPoint, time: TimeInterval) {
        self.id = id
        self.location = location
        self.time = time
    }
}

/// Feedback the view should play. The interpreters decide when; the view decides how.
public enum HapticKind: Sendable, Equatable {
    /// A tap became a click.
    case click
    /// A drag started (the button went down and stays down).
    case dragStart
    case dragEnd
    /// Direct touch: the long press was recognized.
    case longPress
    case keyDown
    /// A modifier latched or locked.
    case modifierLatch
}

public enum TrackpadOutput: Sendable, Equatable {
    case input(InputEvent)
    case haptic(HapticKind)
    /// M4. Two fingers are pinching (only with `TrackpadConfiguration.pinchEnabled`). Incremental:
    /// `scale` is the fingers' distance over what it was at the previous output, `anchor` their
    /// centroid now, `translation` how far the centroid moved since the previous output, all in
    /// the touch surface's points. Feed it to `ViewportController.pinch`. Never sent to the Mac.
    case pinch(scale: CGFloat, anchor: CGPoint, translation: CGSize)
    /// The pinch is over (a finger lifted, a third landed, or the touches were cancelled).
    case pinchEnded
}

/// What a three-finger swipe on the trackpad sends, by the direction the fingers move
/// (docs/M5-DESIGN.md §3.2). The chord travels as ordinary key events, so the Mac needs nothing
/// new: it acts on them while its Mission Control keyboard shortcuts are on. `nil` sends nothing.
public struct ThreeFingerSwipes: Sendable, Equatable {
    /// Mission Control.
    public var up: KeyChord? = .missionControl
    /// The front app's windows (App Exposé).
    public var down: KeyChord? = .appWindows
    /// The next space: the desktop follows the fingers, so the space on the right comes in.
    public var left: KeyChord? = .spaceRight
    public var right: KeyChord? = .spaceLeft

    public init() {}

    public init(up: KeyChord?, down: KeyChord?, left: KeyChord?, right: KeyChord?) {
        self.up = up
        self.down = down
        self.left = left
        self.right = right
    }

    /// Three fingers do nothing, as before M5.
    public static let off = ThreeFingerSwipes(up: nil, down: nil, left: nil, right: nil)

    var isOff: Bool { self == .off }
}

/// Every tunable of the touch interpreters. Distances are in finger points, times in seconds.
public struct TrackpadConfiguration: Sendable, Equatable {
    /// A finger must travel this far before the pointer starts to move.
    public var moveSlop: CGFloat
    /// A touch that travels farther than this is not a tap.
    public var tapSlop: CGFloat
    /// A touch that stays down longer than this is not a tap.
    public var tapMaxDuration: TimeInterval
    /// Tap, then touch again and move (or stay): drag.
    public var tapAndAHalfEnabled: Bool
    /// How soon after a tap the second touch must land, and how long it must stay to start a drag without moving.
    public var tapAndAHalfWindow: TimeInterval
    /// After a tap-and-a-half drag, how long the button stays down once the finger lifts, so the
    /// finger can be repositioned and the drag continued.
    public var dragLiftGrace: TimeInterval
    /// Hold still, then move: drag.
    public var holdToDragEnabled: Bool
    public var holdToDragDelay: TimeInterval
    /// Content follows the fingers (like iOS and the Mac's default). Off: the classic wheel direction.
    public var naturalScrolling: Bool
    /// Multiplies scroll distances.
    public var scrollScale: Double
    public var momentumEnabled: Bool
    public var momentum: MomentumScroller.Configuration
    public var acceleration: PointerAcceleration
    /// The Mac's double-click interval; set from `InputStatus.doubleClickMs`.
    public var doubleClickInterval: TimeInterval
    /// Trackpad mode: how far (in Mac points of pointer travel) two clicks may be apart and count together.
    public var doubleClickDistance: CGFloat
    /// Direct touch: how long a press must stay still to become a long press.
    public var longPressDelay: TimeInterval
    /// Direct touch: how far apart (in view points) two taps may be and count as a double click.
    public var directDoubleTapDistance: CGFloat
    /// M4. Two fingers can pinch (`TrackpadOutput.pinch`). Off, every two-finger pan is a scroll
    /// from the first few points on, as before M4. On, a two-finger gesture is undecided until a
    /// finger has moved `pinchDecisionTravel`; it is a pinch if the distance between the fingers
    /// changed by more than their centroid moved and by more than `pinchMinChange` of itself.
    public var pinchEnabled = false
    public var pinchDecisionTravel: CGFloat = 10
    public var pinchMinChange: CGFloat = 0.08
    /// M5. Trackpad mode: three fingers swiping send a key chord, once per gesture. The third
    /// finger must land within `swipeLandingWindow` of the first; the chord goes out when the
    /// fingers' centroid has travelled `swipeDistance`, in the direction of the larger axis.
    public var threeFingerSwipes = ThreeFingerSwipes()
    public var swipeDistance: CGFloat = 40
    public var swipeLandingWindow: TimeInterval = 0.3

    public init(
        moveSlop: CGFloat = 3, tapSlop: CGFloat = 6, tapMaxDuration: TimeInterval = 0.25,
        tapAndAHalfEnabled: Bool = true, tapAndAHalfWindow: TimeInterval = 0.25, dragLiftGrace: TimeInterval = 0.3,
        holdToDragEnabled: Bool = true, holdToDragDelay: TimeInterval = 0.4, naturalScrolling: Bool = true,
        scrollScale: Double = 1, momentumEnabled: Bool = true, momentum: MomentumScroller.Configuration = .init(),
        acceleration: PointerAcceleration = .init(), doubleClickInterval: TimeInterval = 0.5,
        doubleClickDistance: CGFloat = 8, longPressDelay: TimeInterval = 0.4, directDoubleTapDistance: CGFloat = 24
    ) {
        self.moveSlop = moveSlop
        self.tapSlop = tapSlop
        self.tapMaxDuration = tapMaxDuration
        self.tapAndAHalfEnabled = tapAndAHalfEnabled
        self.tapAndAHalfWindow = tapAndAHalfWindow
        self.dragLiftGrace = dragLiftGrace
        self.holdToDragEnabled = holdToDragEnabled
        self.holdToDragDelay = holdToDragDelay
        self.naturalScrolling = naturalScrolling
        self.scrollScale = scrollScale
        self.momentumEnabled = momentumEnabled
        self.momentum = momentum
        self.acceleration = acceleration
        self.doubleClickInterval = doubleClickInterval
        self.doubleClickDistance = doubleClickDistance
        self.longPressDelay = longPressDelay
        self.directDoubleTapDistance = directDoubleTapDistance
    }
}

/// A finger the interpreters are following.
struct TrackedTouch: Sendable {
    var start: CGPoint
    var startTime: TimeInterval
    var location: CGPoint
    /// The farthest it has been from where it landed.
    var maxDistance: CGFloat = 0

    init(_ sample: TouchSample) {
        start = sample.location
        startTime = sample.time
        location = sample.location
    }

    mutating func move(to point: CGPoint) {
        location = point
        maxDistance = max(maxDistance, hypot(point.x - start.x, point.y - start.y))
    }
}

/// The pinch half of both interpreters: decides between scroll and pinch, then reports the pinch.
struct PinchTracker: Sendable {
    enum Decision { case pinch, scroll }

    private var start: [Int: CGPoint] = [:]
    private var startCentroid: CGPoint = .zero
    private var startDistance: CGFloat = 0
    private var lastCentroid: CGPoint = .zero
    private var lastDistance: CGFloat = 0
    private(set) var isPinching = false

    private static func measure(_ touches: [Int: TrackedTouch]) -> (centroid: CGPoint, distance: CGFloat)? {
        let points = touches.values.map(\.location)
        guard points.count == 2 else { return nil }
        return (
            CGPoint(x: (points[0].x + points[1].x) / 2, y: (points[0].y + points[1].y) / 2),
            hypot(points[0].x - points[1].x, points[0].y - points[1].y)
        )
    }

    /// Two fingers are down: remembers where, to judge what they do next.
    mutating func begin(_ touches: [Int: TrackedTouch]) {
        isPinching = false
        start = touches.mapValues(\.location)
        guard let now = Self.measure(touches) else { return }
        (startCentroid, startDistance) = now
        (lastCentroid, lastDistance) = now
    }

    /// `nil` until a finger has moved far enough to tell: a scroll if the centroid moved at least
    /// as much as the distance between the fingers changed, a pinch once that distance changed
    /// by more than `pinchMinChange` of itself.
    func decision(_ touches: [Int: TrackedTouch], configuration: TrackpadConfiguration) -> Decision? {
        guard let now = Self.measure(touches) else { return nil }
        let travel = touches.map { id, touch in
            start[id].map { hypot(touch.location.x - $0.x, touch.location.y - $0.y) } ?? 0
        }.max() ?? 0
        guard travel >= configuration.pinchDecisionTravel else { return nil }
        let change = abs(now.distance - startDistance)
        let moved = hypot(now.centroid.x - startCentroid.x, now.centroid.y - startCentroid.y)
        if moved >= change || startDistance <= 1 { return .scroll }
        // Opening or closing more than panning, but not by much yet (fingers far apart): wait.
        return change > configuration.pinchMinChange * startDistance ? .pinch : nil
    }

    /// The gesture is a pinch from here on. Reports everything since the fingers landed.
    mutating func startPinching(_ touches: [Int: TrackedTouch], into out: inout [TrackpadOutput]) {
        isPinching = true
        (lastCentroid, lastDistance) = (startCentroid, startDistance)
        update(touches, into: &out)
    }

    mutating func update(_ touches: [Int: TrackedTouch], into out: inout [TrackpadOutput]) {
        guard isPinching, let now = Self.measure(touches) else { return }
        // Fingers that touch each other have no distance to take a ratio of.
        let scale = lastDistance > 1 && now.distance > 1 ? now.distance / lastDistance : 1
        let translation = CGSize(width: now.centroid.x - lastCentroid.x, height: now.centroid.y - lastCentroid.y)
        if now.distance > 1 { lastDistance = now.distance }
        lastCentroid = now.centroid
        guard scale != 1 || translation != .zero else { return }
        out.append(.pinch(scale: scale, anchor: now.centroid, translation: translation))
    }

    mutating func end(into out: inout [TrackpadOutput]) {
        guard isPinching else { return }
        isPinching = false
        out.append(.pinchEnded)
    }
}

/// The scroll half of both interpreters: phases while the fingers pan, then momentum.
struct ScrollTracker: Sendable {
    var momentum = MomentumScroller()
    private(set) var isPanning = false

    var isCoasting: Bool { momentum.isActive }

    mutating func begin(time: TimeInterval, into out: inout [TrackpadOutput]) {
        isPanning = true
        momentum.reset(time: time)
        out.append(.input(.scroll(dx: 0, dy: 0, phase: .began, momentum: .none, lineUnits: false)))
    }

    /// `dx`/`dy`: finger travel in points. Applies direction and scale.
    mutating func pan(
        dx: CGFloat, dy: CGFloat, time: TimeInterval, natural: Bool, scale: Double, into out: inout [TrackpadOutput]
    ) {
        guard isPanning else { return }
        // CGEvent: positive scrolls up/left, which moves content down/right, the way the finger went.
        let sign: Double = natural ? 1 : -1
        let x = Double(dx) * scale * sign
        let y = Double(dy) * scale * sign
        guard x != 0 || y != 0 else { return }
        momentum.track(dx: x, dy: y, time: time)
        out.append(.input(.scroll(dx: Float(x), dy: Float(y), phase: .changed, momentum: .none, lineUnits: false)))
    }

    /// The fingers lifted. Coasts if `coast` and they were moving fast enough.
    mutating func end(time: TimeInterval, coast: Bool, cancelled: Bool = false, into out: inout [TrackpadOutput]) {
        guard isPanning else { return }
        isPanning = false
        out.append(
            .input(.scroll(dx: 0, dy: 0, phase: cancelled ? .cancelled : .ended, momentum: .none, lineUnits: false)))
        if coast, !cancelled, momentum.begin(time: time) {
            out.append(.input(.scroll(dx: 0, dy: 0, phase: .none, momentum: .begin, lineUnits: false)))
        } else {
            momentum.stop()
        }
    }

    mutating func tick(time: TimeInterval, into out: inout [TrackpadOutput]) {
        guard momentum.isActive else { return }
        if let step = momentum.tick(time: time) {
            out.append(
                .input(.scroll(dx: Float(step.dx), dy: Float(step.dy), phase: .none, momentum: .continue, lineUnits: false)))
        } else {
            out.append(.input(.scroll(dx: 0, dy: 0, phase: .none, momentum: .end, lineUnits: false)))
        }
    }

    /// A new touch (or a cancel) stops the coasting.
    mutating func stopCoasting(into out: inout [TrackpadOutput]) {
        guard momentum.isActive else { return }
        momentum.stop()
        out.append(.input(.scroll(dx: 0, dy: 0, phase: .none, momentum: .end, lineUnits: false)))
    }
}

/// Trackpad mode: turns raw touches into pointer input, the way a laptop trackpad would.
///
/// A pure state machine with no clock and no gesture recognizers: the view feeds it every touch
/// phase, and calls `tick(time:)` once per display frame while `needsTicks` is true. See
/// docs/M2-DESIGN.md §4.2 for the gesture table.
public struct TrackpadInterpreter: Sendable {
    public var configuration: TrackpadConfiguration {
        didSet { applyConfiguration() }
    }

    private enum Mode { case idle, oneFinger, twoFingers, threeFingers, ignored }
    private enum Drag { case tapAndAHalf, hold }

    private var touches: [Int: TrackedTouch] = [:]
    private var mode = Mode.idle
    private var sessionStart: TimeInterval = 0
    /// One finger: the pointer (or drag) is moving.
    private var moving = false
    /// One finger: this touch landed just after a tap, so it may become a tap-and-a-half drag.
    private var afterTap = false
    /// When a still finger becomes a drag.
    private var holdDeadline: TimeInterval?
    /// The left button is down for a drag.
    private var drag: Drag?
    /// When the lift grace of a tap-and-a-half drag runs out.
    private var releaseDeadline: TimeInterval?
    private var lastTapTime: TimeInterval?
    private var lastPoint: CGPoint = .zero
    private var speed = SpeedSmoother()
    private var twoFingerTapPossible = false
    private var centroidStart: CGPoint = .zero
    private var centroid: CGPoint = .zero
    private var scroll = ScrollTracker()
    private var pinch = PinchTracker()
    /// Three fingers: the swipe has sent its chord (or has none); nothing more until they lift.
    private var swipeDone = false
    private var clicks = ClickCounter()
    /// Pointer travel in Mac points, so click counting can tell "same place" from "moved away".
    private var travel: CGPoint = .zero

    public init(configuration: TrackpadConfiguration = .init()) {
        self.configuration = configuration
        applyConfiguration()
    }

    /// True while `tick(time:)` must be called every frame: a hold or lift grace is running, or scrolling is coasting.
    public var needsTicks: Bool {
        holdDeadline != nil || releaseDeadline != nil || scroll.isCoasting
    }

    /// True while a drag holds the left button down.
    public var isDragging: Bool { drag != nil }

    /// True while two fingers are pinching.
    public var isPinching: Bool { pinch.isPinching }

    // MARK: Touch phases

    public mutating func began(_ samples: [TouchSample]) -> [TrackpadOutput] {
        guard let time = samples.map(\.time).max() else { return [] }
        var out: [TrackpadOutput] = []
        scroll.stopCoasting(into: &out)
        let wasEmpty = touches.isEmpty
        for sample in samples { touches[sample.id] = TrackedTouch(sample) }

        if wasEmpty {
            sessionStart = time
            moving = false
            afterTap = false
            holdDeadline = nil
        }
        switch (wasEmpty ? Mode.idle : mode, touches.count) {
        case (.idle, 3), (.oneFinger, 3), (.twoFingers, 3):
            // A drag keeps its button; fingers that came too late are a resting hand, not a swipe.
            if !configuration.threeFingerSwipes.isOff, drag == nil, time - sessionStart <= configuration.swipeLandingWindow {
                enterThreeFingers(time: time, into: &out)
            } else {
                enterIgnored(time: time, into: &out)
            }
        case (.idle, 1):
            mode = .oneFinger
            if drag != nil {
                // The finger came back within the lift grace: the drag goes on.
                releaseDeadline = nil
            } else if configuration.tapAndAHalfEnabled, let lastTapTime, time - lastTapTime <= configuration.tapAndAHalfWindow {
                afterTap = true
                holdDeadline = time + configuration.tapAndAHalfWindow
            } else if configuration.holdToDragEnabled {
                holdDeadline = time + configuration.holdToDragDelay
            }
        case (.idle, 2):
            enterTwoFingers(tapPossible: true, into: &out)
        case (.oneFinger, 2):
            // A second finger joined. It can still be a two-finger tap if the first has not done anything yet.
            enterTwoFingers(tapPossible: !moving && drag == nil, into: &out)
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
            guard touches.count == 1, let touch = touches.values.first else { break }
            if !moving {
                // A touch that may still be the second tap of a double tap gets the wider tap slop.
                let slop = afterTap && drag == nil ? configuration.tapSlop : configuration.moveSlop
                guard touch.maxDistance > slop else { break }
                moving = true
                holdDeadline = nil
                if afterTap, drag == nil { startDrag(.tapAndAHalf, into: &out) }
                lastPoint = touch.location
                speed.reset(time: time)
            } else {
                let dx = touch.location.x - lastPoint.x
                let dy = touch.location.y - lastPoint.y
                lastPoint = touch.location
                guard dx != 0 || dy != 0 else { break }
                let gain = configuration.acceleration.gain(speed: speed.add(distance: Double(hypot(dx, dy)), time: time))
                let moveX = Double(dx) * gain
                let moveY = Double(dy) * gain
                travel.x += moveX
                travel.y += moveY
                out.append(.input(.moveRelative(dx: Float(moveX), dy: Float(moveY))))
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
                    guard hypot(now.x - centroidStart.x, now.y - centroidStart.y) > configuration.moveSlop else { break }
                }
                twoFingerTapPossible = false
                centroid = now
                scroll.begin(time: time, into: &out)
            } else {
                scroll.pan(
                    dx: now.x - centroid.x, dy: now.y - centroid.y, time: time, natural: configuration.naturalScrolling,
                    scale: configuration.scrollScale, into: &out)
                centroid = now
            }
        case .threeFingers:
            guard !swipeDone, touches.count == 3 else { break }
            let now = currentCentroid()
            let dx = now.x - centroidStart.x
            let dy = now.y - centroidStart.y
            guard hypot(dx, dy) >= configuration.swipeDistance else { break }
            swipeDone = true
            let swipes = configuration.threeFingerSwipes
            let chord = abs(dx) > abs(dy) ? (dx < 0 ? swipes.left : swipes.right) : (dy < 0 ? swipes.up : swipes.down)
            if let chord { out += chord.events.map(TrackpadOutput.input) }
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
            holdDeadline = nil
            mode = touches.isEmpty ? .idle : .ignored
            if let drag {
                if drag == .tapAndAHalf, configuration.dragLiftGrace > 0 {
                    releaseDeadline = time + configuration.dragLiftGrace
                } else {
                    endDrag(into: &out)
                }
            } else if let touch = lifted.first, touch.maxDistance <= configuration.tapSlop,
                time - touch.startTime <= configuration.tapMaxDuration
            {
                click(.left, time: time, into: &out)
                lastTapTime = time
            }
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
                    out.append(.input(.button(.right, down: true, clickCount: 1)))
                    out.append(.input(.button(.right, down: false, clickCount: 1)))
                    out.append(.haptic(.click))
                }
            } else if lifted.contains(where: { $0.maxDistance > configuration.tapSlop }) {
                twoFingerTapPossible = false
            }
        case .threeFingers, .ignored:
            // The fingers that stay down after a swipe do nothing until they have all lifted.
            mode = touches.isEmpty ? .idle : .ignored
        case .idle:
            break
        }
        return out
    }

    /// The system took the touches away (an incoming call, the app going to the background).
    /// Releases anything held and forgets every touch.
    public mutating func cancelled(time: TimeInterval) -> [TrackpadOutput] {
        var out: [TrackpadOutput] = []
        scroll.end(time: time, coast: false, cancelled: true, into: &out)
        scroll.stopCoasting(into: &out)
        pinch.end(into: &out)
        if drag != nil { endDrag(into: &out) }
        touches.removeAll()
        mode = .idle
        moving = false
        afterTap = false
        holdDeadline = nil
        lastTapTime = nil
        return out
    }

    /// Advances the timers. Call once per display frame while `needsTicks`.
    public mutating func tick(time: TimeInterval) -> [TrackpadOutput] {
        var out: [TrackpadOutput] = []
        if let deadline = holdDeadline, time >= deadline {
            holdDeadline = nil
            if mode == .oneFinger, !moving, drag == nil {
                startDrag(afterTap ? .tapAndAHalf : .hold, into: &out)
            }
        }
        if let deadline = releaseDeadline, time >= deadline {
            endDrag(into: &out)
        }
        scroll.tick(time: time, into: &out)
        return out
    }

    // MARK: Pieces

    private mutating func applyConfiguration() {
        scroll.momentum.configuration = configuration.momentum
        clicks.interval = configuration.doubleClickInterval
        clicks.maxDistance = configuration.doubleClickDistance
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

    private mutating func enterTwoFingers(tapPossible: Bool, into out: inout [TrackpadOutput]) {
        if drag != nil { endDrag(into: &out) }
        holdDeadline = nil
        mode = .twoFingers
        twoFingerTapPossible = tapPossible
        centroidStart = currentCentroid()
        centroid = centroidStart
        pinch.begin(touches)
    }

    /// Three fingers are down in time: whatever the first one or two had begun ends here.
    private mutating func enterThreeFingers(time: TimeInterval, into out: inout [TrackpadOutput]) {
        scroll.end(time: time, coast: false, cancelled: true, into: &out)
        pinch.end(into: &out)
        holdDeadline = nil
        mode = .threeFingers
        swipeDone = false
        centroidStart = currentCentroid()
    }

    private mutating func enterIgnored(time: TimeInterval, into out: inout [TrackpadOutput]) {
        scroll.end(time: time, coast: false, into: &out)
        pinch.end(into: &out)
        if drag != nil { endDrag(into: &out) }
        holdDeadline = nil
        mode = .ignored
    }

    private mutating func startDrag(_ kind: Drag, into out: inout [TrackpadOutput]) {
        drag = kind
        releaseDeadline = nil
        out.append(.input(.button(.left, down: true, clickCount: 1)))
        out.append(.haptic(.dragStart))
    }

    private mutating func endDrag(into out: inout [TrackpadOutput]) {
        drag = nil
        releaseDeadline = nil
        out.append(.input(.button(.left, down: false, clickCount: 1)))
        out.append(.haptic(.dragEnd))
    }

    private mutating func click(_ button: MouseButton, time: TimeInterval, into out: inout [TrackpadOutput]) {
        let count = clicks.click(at: travel, time: time)
        out.append(.input(.button(button, down: true, clickCount: count)))
        out.append(.input(.button(button, down: false, clickCount: count)))
        out.append(.haptic(.click))
    }
}
