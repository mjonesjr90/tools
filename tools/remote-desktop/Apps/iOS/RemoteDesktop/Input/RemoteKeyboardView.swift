import RDInput
import RDProtocol
import SwiftUI
import UIKit

/// An on-screen Mac keyboard (M2-DESIGN §4.4). One multi-touch surface under the key caps hit-tests against the
/// layout, so chords work and a finger sliding off a key releases it. Standalone: depends only on `RDProtocol`
/// and `RDInput`, scales to whatever size it is given.
struct RemoteKeyboardView: View {
    var layout: KeyboardLayout = .macANSI
    var isEnabled: Bool = true
    var onInput: (InputEvent) -> Void

    @State private var display = KeyboardDisplayState()

    init(layout: KeyboardLayout = .macANSI, isEnabled: Bool = true, onInput: @escaping (InputEvent) -> Void) {
        self.layout = layout
        self.isEnabled = isEnabled
        self.onInput = onInput
    }

    var body: some View {
        GeometryReader { proxy in
            let size = proxy.size
            let functionRow = showsFunctionRow(in: size)
            ZStack(alignment: .topLeading) {
                ForEach(layout.frames(in: size, includingFunctionRow: functionRow)) { item in
                    let frame = item.frame.insetBy(dx: 2, dy: 2)
                    KeyCapView(key: item.key, state: display.state(of: item.key))
                        .frame(width: max(frame.width, 0), height: max(frame.height, 0))
                        .offset(x: frame.minX, y: frame.minY)
                }
                KeyboardTouchSurface(layout: layout, size: size, includingFunctionRow: functionRow,
                                     isEnabled: isEnabled, display: display, onInput: onInput)
            }
            .opacity(isEnabled ? 1 : 0.5)
        }
        .frame(idealHeight: 260)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Mac keyboard")
    }

    /// Drops the function row when the keys would get too short to hit.
    private func showsFunctionRow(in size: CGSize) -> Bool {
        let units = layout.height(includingFunctionRow: true)
        guard units > 0 else { return true }
        return size.height / units >= 34
    }
}

/// What the key caps show: pressed, latched and locked keys. Updated by the touch surface's coordinator.
@MainActor @Observable
final class KeyboardDisplayState {
    var pressed: Set<KeySpec.ID> = []
    var latched: Set<KeySpec.ID> = []
    var locked: Set<KeySpec.ID> = []

    func state(of key: KeySpec) -> KeyCapView.State {
        if locked.contains(key.id) { return .locked }
        if latched.contains(key.id) { return .latched }
        if pressed.contains(key.id) { return .pressed }
        return .normal
    }
}

private struct KeyboardTouchSurface: UIViewRepresentable {
    let layout: KeyboardLayout
    let size: CGSize
    let includingFunctionRow: Bool
    let isEnabled: Bool
    let display: KeyboardDisplayState
    let onInput: (InputEvent) -> Void

    func makeCoordinator() -> Coordinator { Coordinator(layout: layout, display: display) }

    func makeUIView(context: Context) -> TouchSurfaceView {
        let view = TouchSurfaceView()
        context.coordinator.view = view
        view.handler = context.coordinator
        return view
    }

    func updateUIView(_ view: TouchSurfaceView, context: Context) {
        let coordinator = context.coordinator
        coordinator.size = size
        coordinator.includingFunctionRow = includingFunctionRow
        coordinator.onInput = onInput
        coordinator.setEnabled(isEnabled)
    }

    static func dismantleUIView(_ view: TouchSurfaceView, coordinator: Coordinator) {
        coordinator.reset()
    }

    @MainActor
    final class Coordinator: TouchSurfaceHandler {
        weak var view: TouchSurfaceView?
        var size: CGSize = .zero
        var includingFunctionRow = true
        var onInput: (InputEvent) -> Void = { _ in }
        private let layout: KeyboardLayout
        private let display: KeyboardDisplayState
        private var state: KeyboardState
        private var isEnabled = true
        private var feedback: UIImpactFeedbackGenerator?

        init(layout: KeyboardLayout, display: KeyboardDisplayState) {
            self.layout = layout
            self.display = display
            state = KeyboardState(layout: layout)
        }

        func setEnabled(_ enabled: Bool) {
            guard enabled != isEnabled else { return }
            isEnabled = enabled
            if !enabled { reset() }
        }

        /// Releases every key and latched modifier (keyboard hidden, disabled, or torn down).
        func reset() {
            emit(state.releaseAll())
            view?.updateTicking()
        }

        var needsTicks: Bool { isEnabled && state.needsTicks }

        private func key(at point: CGPoint) -> KeySpec.ID? {
            layout.key(at: point, in: size, includingFunctionRow: includingFunctionRow)?.id
        }

        func touchesBegan(_ samples: [TouchSample]) {
            guard isEnabled else { return }
            for sample in samples {
                guard let key = key(at: sample.location) else { continue }
                emit(state.press(key, touch: sample.id, time: sample.time))
            }
        }

        func touchesMoved(_ samples: [TouchSample]) {
            guard isEnabled else { return }
            for sample in samples {
                emit(state.move(touch: sample.id, to: key(at: sample.location), time: sample.time))
            }
        }

        func touchesEnded(_ samples: [TouchSample]) {
            for sample in samples {
                emit(state.release(touch: sample.id, time: sample.time))
            }
        }

        func touchesCancelled(time: TimeInterval) {
            reset()
        }

        func tick(time: TimeInterval) {
            guard isEnabled else { return }
            emit(state.tick(time: time))
        }

        private func emit(_ outputs: [KeyboardOutput]) {
            for output in outputs {
                switch output {
                case .input(let event):
                    onInput(event)
                case .haptic:
                    if feedback == nil, let view {
                        feedback = UIImpactFeedbackGenerator(style: .light, view: view)
                    }
                    feedback?.impactOccurred(intensity: 0.6)
                }
            }
            if display.pressed != state.pressed { display.pressed = state.pressed }
            if display.latched != state.latched { display.latched = state.latched }
            if display.locked != state.locked { display.locked = state.locked }
        }
    }
}

#Preview {
    RemoteKeyboardView { print($0) }
        .frame(height: 280)
        .padding(4)
}
