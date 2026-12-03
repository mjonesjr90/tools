import RDInput
import RDProtocol
import SwiftUI
import UIKit

/// Forwards a hardware keyboard to the Mac (M2-DESIGN §4.3). An invisible first responder that turns each
/// `UIPress` into a key event by USB HID usage; repeats come from `KeyRepeater`, since iOS never repeats a press.
struct KeyCaptureView: UIViewRepresentable {
    var isEnabled: Bool = true
    var onInput: (InputEvent) -> Void

    func makeUIView(context: Context) -> CaptureView {
        let view = CaptureView()
        view.onInput = onInput
        return view
    }

    func updateUIView(_ view: CaptureView, context: Context) {
        view.onInput = onInput
        view.setEnabled(isEnabled)
    }

    static func dismantleUIView(_ view: CaptureView, coordinator: ()) {
        view.releaseAll()
    }

    final class CaptureView: UIView {
        var onInput: (InputEvent) -> Void = { _ in }
        private var isEnabled = true
        private var held: Set<KeyCode> = []
        private var repeater = KeyRepeater()
        private var updateLink: UIUpdateLink?

        override init(frame: CGRect) {
            // Sits underneath the video and the touch views, so it never sees touches; presses reach it as
            // first responder.
            super.init(frame: frame)
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

        override var canBecomeFirstResponder: Bool { true }

        override func didMoveToWindow() {
            super.didMoveToWindow()
            if window != nil, isEnabled { becomeFirstResponder() }
        }

        override func resignFirstResponder() -> Bool {
            let resigned = super.resignFirstResponder()
            if resigned { releaseAll() }
            return resigned
        }

        func setEnabled(_ enabled: Bool) {
            guard enabled != isEnabled else { return }
            isEnabled = enabled
            if enabled {
                if window != nil { becomeFirstResponder() }
            } else {
                releaseAll()
            }
        }

        /// Sends `releaseAll` if anything is held. Called on cancel, losing focus, and leaving the screen.
        func releaseAll() {
            repeater.reset()
            stopTicking()
            guard !held.isEmpty else { return }
            held.removeAll()
            onInput(.releaseAll)
        }

        override func pressesBegan(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
            var unhandled: Set<UIPress> = []
            for press in presses {
                guard isEnabled, let code = keyCode(press) else { unhandled.insert(press); continue }
                held.insert(code)
                onInput(.key(code, .down))
                repeater.keyDown(code, time: press.timestamp)
            }
            updateTicking()
            if !unhandled.isEmpty { super.pressesBegan(unhandled, with: event) }
        }

        override func pressesEnded(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
            var unhandled: Set<UIPress> = []
            for press in presses {
                guard let code = keyCode(press), held.contains(code) else { unhandled.insert(press); continue }
                held.remove(code)
                repeater.keyUp(code)
                onInput(.key(code, .up))
            }
            updateTicking()
            if !unhandled.isEmpty { super.pressesEnded(unhandled, with: event) }
        }

        override func pressesCancelled(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
            releaseAll()
            super.pressesCancelled(presses, with: event)
        }

        private func keyCode(_ press: UIPress) -> KeyCode? {
            guard let key = press.key else { return nil }
            return HIDKeyMap.keyCode(hidUsage: UInt16(truncatingIfNeeded: key.keyCode.rawValue))
        }

        private func updateTicking() {
            if repeater.needsTicks {
                guard updateLink == nil else { return }
                let link = UIUpdateLink(view: self, actionTarget: self, selector: #selector(tick))
                link.requiresContinuousUpdates = true
                link.isEnabled = true
                updateLink = link
            } else {
                stopTicking()
            }
        }

        private func stopTicking() {
            updateLink?.isEnabled = false
            updateLink = nil
        }

        @objc private func tick() {
            for event in repeater.tick(time: ProcessInfo.processInfo.systemUptime) {
                onInput(event)
            }
            updateTicking()
        }
    }
}
