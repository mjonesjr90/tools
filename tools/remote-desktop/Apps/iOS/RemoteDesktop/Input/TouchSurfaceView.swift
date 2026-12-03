import RDInput
import UIKit

/// Receives raw touches from a `TouchSurfaceView`. Implementations feed a pure interpreter from `RDInput`
/// (M2-DESIGN §4.2): no gesture recognizers, so there is no recognition delay.
@MainActor
protocol TouchSurfaceHandler: AnyObject {
    func touchesBegan(_ samples: [TouchSample])
    func touchesMoved(_ samples: [TouchSample])
    func touchesEnded(_ samples: [TouchSample])
    func touchesCancelled(time: TimeInterval)
    func tick(time: TimeInterval)
    /// True while the interpreter has timers running (long press, drag grace, momentum, key repeat).
    var needsTicks: Bool { get }
}

/// A transparent multi-touch view that forwards touches as `TouchSample`s in its own coordinates and runs a
/// `UIUpdateLink` only while the handler needs ticks.
final class TouchSurfaceView: UIView {
    weak var handler: (any TouchSurfaceHandler)?
    private var updateLink: UIUpdateLink?

    override init(frame: CGRect) {
        super.init(frame: frame)
        isMultipleTouchEnabled = true
        backgroundColor = .clear
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) {
        handler?.touchesBegan(samples(touches, event))
        updateTicking()
    }

    override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent?) {
        handler?.touchesMoved(samples(touches, event))
        updateTicking()
    }

    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent?) {
        handler?.touchesEnded(samples(touches, event))
        updateTicking()
    }

    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent?) {
        handler?.touchesCancelled(time: event?.timestamp ?? ProcessInfo.processInfo.systemUptime)
        updateTicking()
    }

    /// Call after anything outside touch handling changed the handler's state (for example a reset).
    func updateTicking() {
        let needed = window != nil && (handler?.needsTicks ?? false)
        if needed, updateLink == nil {
            let link = UIUpdateLink(view: self, actionTarget: self, selector: #selector(tick))
            link.requiresContinuousUpdates = true
            link.isEnabled = true
            updateLink = link
        } else if !needed, let link = updateLink {
            link.isEnabled = false
            updateLink = nil
        }
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        updateTicking()
    }

    @objc private func tick() {
        // Same clock as `UITouch.timestamp`.
        handler?.tick(time: ProcessInfo.processInfo.systemUptime)
        updateTicking()
    }

    /// One sample per touch: the newest coalesced position, so a 120 Hz screen does not double the work.
    private func samples(_ touches: Set<UITouch>, _ event: UIEvent?) -> [TouchSample] {
        touches.map { touch in
            let newest = event?.coalescedTouches(for: touch)?.last ?? touch
            return TouchSample(id: Self.id(of: touch), location: newest.preciseLocation(in: self), time: newest.timestamp)
        }
        .sorted { $0.id < $1.id }
    }

    /// A `UITouch` object stays the same for the whole life of one finger on the screen.
    private static func id(of touch: UITouch) -> Int {
        ObjectIdentifier(touch).hashValue
    }
}
