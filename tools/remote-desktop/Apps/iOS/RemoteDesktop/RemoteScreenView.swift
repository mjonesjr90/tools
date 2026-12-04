import RDInput
import RDProtocol
import SwiftUI

/// The Mac's screen with the input surfaces stacked exactly over it (M2-DESIGN §4.5). M5 makes this the
/// secondary pane of an `ArrangementView` on the iPhone Duo.
struct RemoteScreenView: View {
    let model: SessionModel
    /// False while a sheet or menu is up, so the hardware keyboard does not type into the Mac.
    var capturesKeyboard = true

    var body: some View {
        ZStack {
            KeyCaptureView(isEnabled: model.canControl && capturesKeyboard, onInput: model.send)
            VideoDisplayView(layer: model.displayLayer, pictureRect: model.viewport.pictureRect)
            CursorLayerView(model: model)
                .allowsHitTesting(false)
            switch model.inputMode {
            case .trackpad:
                RemoteTrackpadView(configuration: model.inputConfiguration, isEnabled: model.canControl,
                                   onInput: model.send, onPinch: model.pinch)
            case .direct:
                DirectTouchView(viewport: model.viewport, epoch: model.videoEpoch, configuration: model.inputConfiguration,
                                isEnabled: model.canControl, onInput: model.send, onPinch: model.pinch)
            }
        }
        .onGeometryChange(for: CGSize.self) { $0.size } action: { model.setViewSize($0) }
    }
}

/// The overlay at the bottom of the session: the on-screen keyboard on a material. M5 adds a trackpad under it.
struct InputDeckView: View {
    let isEnabled: Bool
    let onInput: (InputEvent) -> Void

    var body: some View {
        RemoteKeyboardView(isEnabled: isEnabled, onInput: onInput)
            .padding(.horizontal, 4)
            .padding(.top, 6)
            .padding(.bottom, 2)
            .background(.ultraThinMaterial)
    }
}
