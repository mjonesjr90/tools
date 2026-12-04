import QuartzCore

/// Calls an action once per display frame while running (`CADisplayLink`).
@MainActor
final class FrameTicker: NSObject {
    private let action: @MainActor () -> Void
    private var link: CADisplayLink?

    init(action: @escaping @MainActor () -> Void) {
        self.action = action
    }

    var isRunning: Bool {
        get { link != nil }
        set {
            guard newValue != isRunning else { return }
            if newValue {
                let link = CADisplayLink(target: self, selector: #selector(tick))
                link.add(to: .main, forMode: .common)
                self.link = link
            } else {
                link?.invalidate()
                link = nil
            }
        }
    }

    @objc private func tick() {
        action()
    }
}
