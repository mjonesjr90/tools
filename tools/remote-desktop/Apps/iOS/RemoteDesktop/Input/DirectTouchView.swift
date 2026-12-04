import RDInput
import RDProtocol
import SwiftUI
import UIKit

/// Direct touch: a tap clicks where the finger is, a pan scrolls, a long press drags or right-clicks
/// (M2-DESIGN §4.2). Lies exactly over the video; `viewport` maps its points to the Mac's display.
struct DirectTouchView: View {
    var viewport: ViewportMapping
    /// `VideoConfig.epoch` of the picture being touched; the agent drops absolute moves from an old epoch.
    var epoch: UInt8 = 0
    var configuration: TrackpadConfiguration = .init()
    var isEnabled: Bool = true
    var onInput: (InputEvent) -> Void
    /// `.pinch` and `.pinchEnded` (only with `TrackpadConfiguration.pinchEnabled`): zoom the picture.
    var onPinch: (TrackpadOutput) -> Void = { _ in }

    var body: some View {
        DirectTouchSurface(viewport: viewport, epoch: epoch, configuration: configuration, isEnabled: isEnabled,
                           onInput: onInput, onPinch: onPinch)
            .accessibilityLabel("Mac screen")
            .accessibilityHint("Tap to click, drag to scroll, touch and hold to drag")
    }
}

private struct DirectTouchSurface: UIViewRepresentable {
    let viewport: ViewportMapping
    let epoch: UInt8
    let configuration: TrackpadConfiguration
    let isEnabled: Bool
    let onInput: (InputEvent) -> Void
    let onPinch: (TrackpadOutput) -> Void

    func makeCoordinator() -> Coordinator { Coordinator(viewport: viewport, configuration: configuration) }

    func makeUIView(context: Context) -> TouchSurfaceView {
        let view = TouchSurfaceView()
        context.coordinator.view = view
        view.handler = context.coordinator
        return view
    }

    func updateUIView(_ view: TouchSurfaceView, context: Context) {
        let coordinator = context.coordinator
        coordinator.onInput = onInput
        coordinator.onPinch = onPinch
        coordinator.setEnabled(isEnabled)
        coordinator.setConfiguration(configuration)
        coordinator.setViewport(viewport, epoch: epoch)
    }

    static func dismantleUIView(_ view: TouchSurfaceView, coordinator: Coordinator) {
        coordinator.reset()
    }

    @MainActor
    final class Coordinator: TouchSurfaceHandler {
        weak var view: TouchSurfaceView?
        var onInput: (InputEvent) -> Void = { _ in }
        var onPinch: (TrackpadOutput) -> Void = { _ in }
        private var configuration: TrackpadConfiguration
        private var interpreter: DirectTouchInterpreter
        private var isEnabled = true
        private var feedback: UIImpactFeedbackGenerator?

        init(viewport: ViewportMapping, configuration: TrackpadConfiguration) {
            self.configuration = configuration
            interpreter = DirectTouchInterpreter(viewport: viewport, configuration: configuration)
        }

        func setEnabled(_ enabled: Bool) {
            guard enabled != isEnabled else { return }
            isEnabled = enabled
            if !enabled { reset() }
        }

        func setConfiguration(_ new: TrackpadConfiguration) {
            guard new != configuration else { return }
            configuration = new
            interpreter.configuration = new
        }

        func setViewport(_ viewport: ViewportMapping, epoch: UInt8) {
            if interpreter.viewport != viewport { interpreter.viewport = viewport }
            if interpreter.epoch != epoch { interpreter.epoch = epoch }
        }

        func reset() {
            emit(interpreter.cancelled(time: ProcessInfo.processInfo.systemUptime))
            view?.updateTicking()
        }

        var needsTicks: Bool { isEnabled && interpreter.needsTicks }

        func touchesBegan(_ samples: [TouchSample]) {
            guard isEnabled else { return }
            emit(interpreter.began(samples))
        }

        func touchesMoved(_ samples: [TouchSample]) {
            guard isEnabled else { return }
            emit(interpreter.moved(samples))
        }

        func touchesEnded(_ samples: [TouchSample]) {
            guard isEnabled else { return }
            emit(interpreter.ended(samples))
        }

        func touchesCancelled(time: TimeInterval) {
            emit(interpreter.cancelled(time: time))
        }

        func tick(time: TimeInterval) {
            guard isEnabled else { return }
            emit(interpreter.tick(time: time))
        }

        private func emit(_ outputs: [TrackpadOutput]) {
            for output in outputs {
                switch output {
                case .input(let event):
                    onInput(event)
                case .haptic:
                    if feedback == nil, let view {
                        feedback = UIImpactFeedbackGenerator(style: .medium, view: view)
                    }
                    feedback?.impactOccurred()
                case .pinch, .pinchEnded:
                    onPinch(output)
                }
            }
        }
    }
}
