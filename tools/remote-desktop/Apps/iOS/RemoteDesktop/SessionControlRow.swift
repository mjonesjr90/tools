import RDProtocol
import SwiftUI

/// The session's controls, built once and shown by both the system toolbar and the laptop pose's control row
/// (M5-DESIGN §3.3–3.4), so the two cannot drift. Every control is an image-labelled `Button` or `Menu`, which is
/// what the toolbar puts in either its horizontal or its vertical bar.
@MainActor
struct SessionControls {
    var disconnect: () -> Void
    var isZoomed: Bool
    var fit: () -> Void
    var inputMode: Binding<SessionModel.InputMode>
    var naturalScrolling: Binding<Bool>
    var statsDisplay: Binding<SessionSettings.StatsDisplay>
    /// A full keyboard is showing in the deck.
    var showsKeyboard: Bool
    var toggleKeyboard: () -> Void
    var canControl: Bool
    var send: (InputEvent) -> Void
    var showTuning: () -> Void
    /// Clipboard sharing, when the Mac shares clipboards in this session (M7); `nil` hides the control.
    var clipboard: SessionClipboard? = nil

    var disconnectButton: some View {
        Button("Disconnect", systemImage: "xmark", role: .close, action: disconnect)
    }

    var fitButton: some View {
        Button("Fit", systemImage: "arrow.down.right.and.arrow.up.left", action: fit)
    }

    var inputModeMenu: some View {
        Menu("Input Mode", systemImage: inputModeSymbol) {
            Picker("Input Mode", selection: inputMode) {
                Label("Trackpad", systemImage: "rectangle.and.hand.point.up.left").tag(SessionModel.InputMode.trackpad)
                Label("Direct Touch", systemImage: "hand.point.up.left").tag(SessionModel.InputMode.direct)
            }
            Toggle("Natural Scrolling", isOn: naturalScrolling)
            Picker("Statistics", systemImage: "gauge.with.dots.needle.33percent", selection: statsDisplay) {
                ForEach(SessionSettings.StatsDisplay.allCases) { Text($0.title).tag($0) }
            }
            .pickerStyle(.menu)
        }
    }

    var keyboardButton: some View {
        Button(showsKeyboard ? "Hide Keyboard" : "Show Keyboard",
               systemImage: showsKeyboard ? "keyboard.chevron.compact.down" : "keyboard", action: toggleKeyboard)
    }

    var shortcutsMenu: some View {
        ShortcutsMenu(onInput: send)
            .disabled(!canControl)
    }

    /// The Clipboard control and its panel. Reads the clipboard's state in its own view.
    @ViewBuilder
    var clipboardButton: some View {
        if let clipboard { ClipboardControl(clipboard: clipboard) }
    }

    #if DEBUG
    var tuningButton: some View {
        Button("Trackpad Tuning", systemImage: "slider.horizontal.3", action: showTuning)
    }
    #endif

    private var inputModeSymbol: String {
        inputMode.wrappedValue == .trackpad ? "rectangle.and.hand.point.up.left" : "hand.point.up.left"
    }
}

/// The laptop pose's control row (M5-DESIGN §3.3, Q1 = B): with the navigation and status bars hidden, the
/// screen pane draws the toolbar's controls in a thin row above the picture. Disconnect at the leading end, the
/// rest trailing; icons only, each at least 44 pt wide.
struct SessionControlRow: View {
    let controls: SessionControls

    var body: some View {
        HStack(spacing: 4) {
            controls.disconnectButton
            Spacer(minLength: 0)
            if controls.isZoomed { controls.fitButton }
            controls.inputModeMenu
            controls.keyboardButton
            controls.shortcutsMenu
            controls.clipboardButton
            #if DEBUG
            controls.tuningButton
            #endif
        }
        .buttonStyle(ControlRowButtonStyle())
        .menuStyle(.button)
        .labelStyle(.iconOnly)
        .padding(.horizontal, 8)
        .foregroundStyle(.white)
    }
}

/// An icon in the control row: a 44 pt wide target the row's height, dimmed while pressed or disabled.
private struct ControlRowButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        ControlRowButton(configuration: configuration)
    }

    private struct ControlRowButton: View {
        let configuration: ButtonStyleConfiguration
        @Environment(\.isEnabled) private var isEnabled

        var body: some View {
            configuration.label
                .font(.system(size: 17, weight: .medium))
                .frame(minWidth: 44, maxHeight: .infinity)
                .contentShape(.rect)
                .opacity(!isEnabled ? 0.35 : configuration.isPressed ? 0.5 : 1)
        }
    }
}

#if DEBUG
#Preview("Control row, 669 pt", traits: .fixedLayout(width: 669, height: 36)) {
    SessionControlRow(controls: SessionControls(
        disconnect: {}, isZoomed: true, fit: {}, inputMode: .constant(.trackpad), naturalScrolling: .constant(true),
        statsDisplay: .constant(.off), showsKeyboard: true, toggleKeyboard: {}, canControl: true, send: { _ in },
        showTuning: {}))
    .background(.black)
}
#endif
