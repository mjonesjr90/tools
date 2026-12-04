import RDInput
import RDProtocol
import RDSession
import SwiftUI

/// The session screen: the Mac's screen with input while streaming, otherwise the connection state.
struct SessionView: View {
    let model: SessionModel
    let reconnect: () -> Void
    let close: () -> Void
    /// The Keyboard button: the deck's `isLayered` when it was pressed, nil when off (`InputDeckView.keyboardToggle`).
    @State private var keyboardToggle: Bool?
    @State private var showsTuning = false
    /// What the deck shows, as it reported it.
    @State private var deckLayout = DeckLayout.hidden
    /// The iPhone Duo folded like a laptop (`DeckLayout.isLaptop`).
    @State private var isLaptop = false

    var body: some View {
        if let stream = model.shownStream {
            streaming(agentName: stream.agentName, config: stream.config)
        } else {
            status
        }
    }

    /// The Mac's screen with the input deck (M5-DESIGN §3.3): an `ArrangementView` that layers the deck over the
    /// screen when the device is flat (every iPhone and iPad, and the iPhone Duo open or closed), and puts it
    /// below or beside the screen when the Duo is folded like a laptop or a book.
    private func streaming(agentName: String, config: VideoConfig) -> some View {
        let controls = controls
        return NavigationStack {
            ArrangementView {
                InputDeckView(model: model, keyboardToggle: keyboardToggle) { layout, laptop in
                    if layout != deckLayout { deckLayout = layout }
                    if laptop != isLaptop { isLaptop = laptop }
                }
            } secondary: {
                RemoteScreenView(model: model, config: config, capturesKeyboard: !showsTuning,
                                 hidesStats: deckLayout.kind == .overlay, controlRow: isLaptop ? controls : nil)
            }
            .arrangementViewStyle(.overlay)
            .background(.black, ignoresSafeAreaEdges: .all)
            .navigationTitle(agentName)
            .navigationBarTitleDisplayMode(.inline)
            .toolbarBackground(.hidden, for: .navigationBar)
            .toolbar { sessionToolbar(controls) }
            // Folded like a laptop the screen pane shows its own control row instead (Q1 = B).
            .toolbarVisibility(isLaptop ? .hidden : .automatic, for: .navigationBar)
            .statusBarHidden(isLaptop)
            .sheet(isPresented: $showsTuning) {
                TrackpadTuningView(configuration: Binding(
                    get: { model.trackpadConfiguration },
                    set: { model.trackpadConfiguration = $0 }))
                .presentationDetents([.medium, .large])
            }
        }
    }

    /// On in the deck's current pose, or off; a toggle left from another pose counts as off, so one press shows.
    private func toggleKeyboard() {
        let isLayered = deckLayout.kind == .hidden || deckLayout.kind == .overlay
        keyboardToggle = keyboardToggle == isLayered ? nil : isLayered
    }

    /// The controls of the toolbar and of the laptop pose's row. Reads only state that changes at human pace:
    /// `isZoomed` is stored apart from the viewport for this.
    private var controls: SessionControls {
        SessionControls(
            disconnect: close, isZoomed: model.isZoomed, fit: model.fitToView,
            inputMode: Binding(get: { model.inputMode }, set: { model.inputMode = $0 }),
            naturalScrolling: Binding(get: { model.trackpadConfiguration.naturalScrolling },
                                      set: { model.trackpadConfiguration.naturalScrolling = $0 }),
            statsDisplay: Binding(get: { model.statsDisplay }, set: { model.statsDisplay = $0 }),
            showsKeyboard: deckLayout.showsKeyboard, toggleKeyboard: toggleKeyboard,
            canControl: model.canControl, send: model.send, showTuning: { showsTuning = true },
            // Changes once a session: the button reads the clipboard's fast state in its own view.
            clipboard: model.clipboard.isAvailable ? model.clipboard : nil)
    }

    /// One item each, so the bar can drop the least needed first where it is short (M5-DESIGN §3.4).
    @ToolbarContentBuilder
    private func sessionToolbar(_ controls: SessionControls) -> some ToolbarContent {
        ToolbarItem(placement: .cancellationAction) { controls.disconnectButton }
            .visibilityPriority(.high)
        if controls.isZoomed {
            ToolbarItem(placement: .primaryAction) { controls.fitButton }
                .visibilityPriority(.low)
        }
        ToolbarItem(placement: .primaryAction) { controls.inputModeMenu }
        ToolbarItem(placement: .primaryAction) { controls.keyboardButton }
            .visibilityPriority(.high)
        ToolbarItem(placement: .primaryAction) { controls.shortcutsMenu }
        if controls.clipboard != nil {
            // The sixth item: where five fill the bar (the Duo's outer display) it goes to the overflow.
            ToolbarItem(placement: .primaryAction) { controls.clipboardButton }
                .visibilityPriority(.low)
        }
        #if DEBUG
        ToolbarItem(placement: .primaryAction) { controls.tuningButton }
            .visibilityPriority(.low)
        #endif
    }

    private var status: some View {
        NavigationStack {
            VStack(spacing: 24) {
                Image(systemName: symbol)
                    .font(.system(size: 64))
                    .foregroundStyle(tint)
                    .symbolEffect(.pulse, isActive: isWaiting)
                Text(title)
                    .font(.title2.bold())
                    .multilineTextAlignment(.center)
                if let endpoint = model.endpoint {
                    Text(verbatim: "\(endpoint.host):\(endpoint.port)")
                        .font(.callout.monospaced())
                        .foregroundStyle(.secondary)
                }
                if let roundTrip = model.roundTrip, case .connected = model.phase {
                    Grid(alignment: .leading, horizontalSpacing: 16, verticalSpacing: 8) {
                        GridRow {
                            Text("Round trip")
                            Text("\(roundTrip.rttMs, format: .number.precision(.fractionLength(1))) ms")
                        }
                        GridRow {
                            Text("Smoothed")
                            Text("\(roundTrip.smoothedRttMs, format: .number.precision(.fractionLength(1))) ms")
                        }
                    }
                    .font(.body.monospacedDigit())
                }
                if let failure = model.videoFailed {
                    Text(Self.describe(failure))
                        .multilineTextAlignment(.center)
                        .foregroundStyle(.secondary)
                    Button("Retry", systemImage: "arrow.clockwise", action: model.retryVideo)
                        .buttonStyle(.borderedProminent)
                }
                if case .ended = model.phase {
                    Button("Reconnect", systemImage: "arrow.clockwise", action: reconnect)
                        .buttonStyle(.borderedProminent)
                }
            }
            .padding()
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Disconnect", systemImage: "xmark", role: .close, action: close)
                }
            }
        }
    }

    private static func describe(_ failure: VideoFailed) -> String {
        switch failure.code {
        case .permissionDenied: "The Mac can't share its screen: allow Screen Recording for Remote Desktop Agent, then relaunch the agent."
        case .displayNotFound: "The Mac's display wasn't found."
        default: "The Mac couldn't start video: \(failure.message)"
        }
    }

    private var isWaiting: Bool {
        switch model.phase {
        case .connecting, .handshaking: true
        default: false
        }
    }

    private var title: String {
        switch model.phase {
        case .idle: "Not connected"
        case .connecting: "Connecting…"
        case .handshaking: "Saying hello…"
        case .connected(let agentName, let version): "Connected to \(agentName)\nprotocol v\(version)"
        case .streaming(let agentName, _): "Streaming from \(agentName)"
        case .ended(let message): message
        }
    }

    private var symbol: String {
        switch model.phase {
        case .connected: "checkmark.circle"
        case .ended: "exclamationmark.triangle"
        default: "antenna.radiowaves.left.and.right"
        }
    }

    private var tint: Color {
        switch model.phase {
        case .connected: .green
        case .ended: .orange
        default: .secondary
        }
    }
}
