import RDInput
import RDProtocol
import SwiftUI

/// The input deck, the primary pane of the session's `ArrangementView` (M5-DESIGN §3.3). Layered over the screen
/// it is the M2 keyboard overlay, shown with the Keyboard button. Beside the screen (the iPhone Duo folded) it is
/// a laptop's lower half: keyboard above a trackpad when there is room for both, otherwise a trackpad over a row of
/// keys. `DeckLayout` decides from the deck's size and whether it is layered.
///
/// The deck's trackpad is always a trackpad, whatever input mode the screen is in: it moves the pointer as a
/// laptop's would. The keyboard and trackpad views stay standalone; this is the one place that knows the model.
struct InputDeckView: View {
    let model: SessionModel
    /// The Keyboard button, as the `isLayered` value of the pose it was pressed in (nil: not pressed). Layered:
    /// show the keyboard. Beside the screen: swap what the size gives by itself. A toggle from the other pose
    /// counts as off, so a fold clears it in the same layout pass (no second pass that the toolbar could miss).
    var keyboardToggle: Bool?
    /// The layout drawn, and whether it is the laptop pose (the screen then hides the bars and shows its row).
    var onLayout: (DeckLayout, _ isLaptop: Bool) -> Void = { _, _ in }

    @Environment(\.overlayArrangementZIndex) private var zIndex

    private var isLayered: Bool { zIndex > 0 }

    var body: some View {
        GeometryReader { proxy in
            let report = Report(
                layout: DeckLayout.resolve(size: proxy.size, isLayered: isLayered, keyboardToggled: keyboardToggle == isLayered),
                isLaptop: DeckLayout.isLaptop(size: proxy.size, isLayered: isLayered))
            DeckContent(model: model, layout: report.layout, bottomInset: proxy.safeAreaInsets.bottom)
                .onChange(of: report, initial: true) { old, new in
                    // Nothing stays down when keys or a trackpad go away, or the deck moves (R4).
                    if old.layout.kind != new.layout.kind { model.send(.releaseAll) }
                    model.setDeckHasTrackpad(new.layout.hasTrackpad)
                    onLayout(new.layout, new.isLaptop)
                }
        }
        .background {
            // Layered, the deck draws nothing outside the keyboard, so touches there reach the screen.
            if !isLayered { Color(uiColor: .systemGray6).ignoresSafeArea() }
        }
        .onDisappear { model.setDeckHasTrackpad(false) }
    }

    private struct Report: Equatable {
        var layout: DeckLayout
        var isLaptop: Bool
    }
}

/// Draws a resolved `DeckLayout` in the deck's safe area.
private struct DeckContent: View {
    let model: SessionModel
    let layout: DeckLayout
    /// The home indicator's band under the deck: the layered keyboard's material runs into it.
    let bottomInset: CGFloat

    var body: some View {
        ZStack(alignment: .topLeading) {
            switch layout {
            case .hidden:
                Color.clear.allowsHitTesting(false)
            case .overlay(let rect):
                // The M2 overlay: the keyboard on a material, along the bottom edge.
                keyboard(.macANSI)
                    .padding(.horizontal, 4)
                    .padding(.top, 6)
                    .padding(.bottom, 2)
                    .frame(width: rect.width, height: rect.height)
                    .background(alignment: .top) {
                        Rectangle().fill(.ultraThinMaterial).frame(height: rect.height + bottomInset)
                    }
                    .offset(x: rect.minX, y: rect.minY)
                    .transition(.move(edge: .bottom))
            case .full(let keyboardRect, let trackpadRect):
                place(keyboard(.macANSI).padding(.horizontal, 4).padding(.top, 4), in: keyboardRect)
                place(trackpad.padding(.horizontal, 8), in: trackpadRect)
            case .compact(let trackpadRect, let keyRow, let keyboardRect):
                place(trackpad.padding([.horizontal, .top], 8), in: trackpadRect)
                place(keyboard(.compact).padding(.horizontal, 4), in: keyRow)
                if let keyboardRect {
                    place(keyboard(.macANSI).padding([.horizontal, .top], 4)
                              .background(Color(uiColor: .systemGray6)),
                          in: keyboardRect)
                }
            }
        }
        .animation(.snappy, value: layout.kind)
    }

    private func place(_ view: some View, in rect: CGRect) -> some View {
        view
            .frame(width: rect.width, height: rect.height)
            .offset(x: rect.minX, y: rect.minY)
    }

    private func keyboard(_ layout: KeyboardLayout) -> some View {
        RemoteKeyboardView(layout: layout, isEnabled: model.canControl, onInput: model.send)
    }

    /// A trackpad in every input mode (M5-DESIGN §3.3, Q3). Pinches zoom about the pointer: the deck's touch
    /// points are not on the picture.
    private var trackpad: some View {
        RemoteTrackpadView(configuration: model.inputConfiguration, isEnabled: model.canControl,
                           onInput: model.send, onPinch: { model.pinch($0, anchor: .pointer) })
            .trackpadStyle(.surface)
    }
}

extension DeckLayout {
    /// The case alone: a change of it releases every key and button.
    enum Kind { case hidden, overlay, full, compact, compactKeyboard }

    var kind: Kind {
        switch self {
        case .hidden: .hidden
        case .overlay: .overlay
        case .full: .full
        case .compact(_, _, let keyboard): keyboard == nil ? .compact : .compactKeyboard
        }
    }

    /// A trackpad is showing: the zoomed picture follows the pointer.
    var hasTrackpad: Bool {
        kind == .full || kind == .compact
    }

    /// A full keyboard is showing (the Keyboard button's state).
    var showsKeyboard: Bool {
        switch kind {
        case .overlay, .full, .compactKeyboard: true
        case .hidden, .compact: false
        }
    }
}

#if DEBUG
/// A deck at a measured size (M5-DESIGN §3.1) on the demo session.
private struct DeckPreview: View {
    let isLayered: Bool
    var keyboardToggled = false
    @State private var model = SessionModel()

    var body: some View {
        InputDeckView(model: model, keyboardToggle: keyboardToggled ? isLayered : nil)
            .environment(\.overlayArrangementZIndex, isLayered ? 1 : 0)
            .onAppear { model.startDemo() }
    }
}

#Preview("Laptop deck", traits: .fixedLayout(width: 669, height: 421.5)) {
    DeckPreview(isLayered: false)
}

#Preview("Book deck", traits: .fixedLayout(width: 371.5, height: 553)) {
    DeckPreview(isLayered: false)
}

#Preview("Outer display, layered, keyboard on", traits: .fixedLayout(width: 466, height: 678)) {
    DeckPreview(isLayered: true, keyboardToggled: true)
}
#endif
