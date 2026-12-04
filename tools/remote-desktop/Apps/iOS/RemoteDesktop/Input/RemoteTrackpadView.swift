import RDInput
import RDProtocol
import SwiftUI
import UIKit

/// A trackpad: one finger moves the pointer, taps click, two fingers scroll or right-click (M2-DESIGN §4.2).
/// Standalone: depends only on `RDProtocol` and `RDInput`, takes whatever size it is given. Transparent by default
/// so it can sit over the video; `.trackpadStyle(.surface)` draws a pad for an input deck.
struct RemoteTrackpadView: View {
    enum Style { case transparent, surface }

    var configuration: TrackpadConfiguration = .init()
    var isEnabled: Bool = true
    var onInput: (InputEvent) -> Void
    /// `.pinch` and `.pinchEnded` (only with `TrackpadConfiguration.pinchEnabled`): zoom the picture.
    var onPinch: (TrackpadOutput) -> Void = { _ in }
    private var style: Style = .transparent

    init(configuration: TrackpadConfiguration = .init(), isEnabled: Bool = true,
         onInput: @escaping (InputEvent) -> Void, onPinch: @escaping (TrackpadOutput) -> Void = { _ in }) {
        self.configuration = configuration
        self.isEnabled = isEnabled
        self.onInput = onInput
        self.onPinch = onPinch
    }

    func trackpadStyle(_ style: Style) -> Self {
        var copy = self
        copy.style = style
        return copy
    }

    var body: some View {
        TrackpadSurface(configuration: configuration, isEnabled: isEnabled, onInput: onInput, onPinch: onPinch)
            .background {
                if style == .surface {
                    RoundedRectangle(cornerRadius: 16, style: .continuous)
                        .fill(.fill.tertiary)
                }
            }
            .accessibilityLabel("Trackpad")
            .accessibilityHint("Move one finger to move the Mac's pointer, tap to click, two fingers to scroll")
    }
}

private struct TrackpadSurface: UIViewRepresentable {
    let configuration: TrackpadConfiguration
    let isEnabled: Bool
    let onInput: (InputEvent) -> Void
    let onPinch: (TrackpadOutput) -> Void

    func makeCoordinator() -> Coordinator { Coordinator(configuration: configuration) }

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
        private var interpreter: TrackpadInterpreter
        private var isEnabled = true
        private var feedback: UIImpactFeedbackGenerator?

        init(configuration: TrackpadConfiguration) {
            self.configuration = configuration
            interpreter = TrackpadInterpreter(configuration: configuration)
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

        /// Ends whatever is in progress (releasing a held drag button) and drops timers.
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

#Preview {
    RemoteTrackpadView { print($0) }
        .trackpadStyle(.surface)
        .padding()
}
