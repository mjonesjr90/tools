import RDProtocol
import RDSession
import SwiftUI

/// The session screen: the Mac's screen with input while streaming, otherwise the connection state.
struct SessionView: View {
    let model: SessionModel
    let reconnect: () -> Void
    let close: () -> Void
    @State private var showsKeyboard = false
    @State private var showsTuning = false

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
        NavigationStack {
            ArrangementView {
                ZStack(alignment: .bottom) {
                    Color.clear.allowsHitTesting(false)
                    if showsKeyboard {
                        InputDeckView(isEnabled: model.canControl, onInput: model.send)
                            .transition(.move(edge: .bottom))
                    }
                }
                .animation(.snappy, value: showsKeyboard)
            } secondary: {
                screen(config: config)
            }
            .arrangementViewStyle(.overlay)
            .background(.black, ignoresSafeAreaEdges: .all)
            .navigationTitle(agentName)
            .navigationBarTitleDisplayMode(.inline)
            .toolbarBackground(.hidden, for: .navigationBar)
            .toolbar { sessionToolbar }
            .onChange(of: showsKeyboard) { _, shown in
                if !shown { model.send(.releaseAll) }
            }
            .sheet(isPresented: $showsTuning) {
                TrackpadTuningView(configuration: Binding(
                    get: { model.trackpadConfiguration },
                    set: { model.trackpadConfiguration = $0 }))
                .presentationDetents([.medium, .large])
            }
        }
    }

    private func screen(config: VideoConfig) -> some View {
        RemoteScreenView(model: model, capturesKeyboard: !showsTuning)
            .ignoresSafeArea()
            // Each overlay reads its fast-changing state inside `Isolated`, so a stats tick or input-status
            // change re-renders only that overlay, not this view and its toolbar: an open menu would
            // otherwise be rebuilt every second and flicker.
            .overlay(alignment: .top) { Isolated {
                if let badge = model.badge {
                    Label(badge, systemImage: "arrow.triangle.2.circlepath")
                        .font(.footnote.bold())
                        .padding(.horizontal, 12)
                        .padding(.vertical, 6)
                        .background(.thinMaterial, in: .capsule)
                        .padding(.top, 4)
                        .allowsHitTesting(false)
                        .symbolEffect(.rotate, options: .repeat(.continuous))
                } else {
                    inputBanner
                }
            } }
            .overlay(alignment: .bottomLeading) {
                if !showsKeyboard, model.statsDisplay != .off {
                    Isolated {
                        StatsOverlay(values: statsValues(config: config), detailed: model.statsDisplay == .detailed)
                    }
                    .padding()
                    .allowsHitTesting(false)
                }
            }
    }

    @ToolbarContentBuilder
    private var sessionToolbar: some ToolbarContent {
        ToolbarItem(placement: .cancellationAction) {
            Button("Disconnect", systemImage: "xmark", role: .close, action: close)
        }
        ToolbarItemGroup(placement: .primaryAction) {
            if model.isZoomed {
                Button("Fit", systemImage: "arrow.down.right.and.arrow.up.left", action: model.fitToView)
            }
            Menu("Input Mode", systemImage: inputModeSymbol) {
                Picker("Input Mode", selection: Binding(get: { model.inputMode }, set: { model.inputMode = $0 })) {
                    Label("Trackpad", systemImage: "rectangle.and.hand.point.up.left").tag(SessionModel.InputMode.trackpad)
                    Label("Direct Touch", systemImage: "hand.point.up.left").tag(SessionModel.InputMode.direct)
                }
                Toggle("Natural Scrolling", isOn: Binding(
                    get: { model.trackpadConfiguration.naturalScrolling },
                    set: { model.trackpadConfiguration.naturalScrolling = $0 }))
                Picker("Statistics", systemImage: "gauge.with.dots.needle.33percent",
                       selection: Binding(get: { model.statsDisplay }, set: { model.statsDisplay = $0 })) {
                    ForEach(SessionSettings.StatsDisplay.allCases) { Text($0.title).tag($0) }
                }
                .pickerStyle(.menu)
            }
            Button(showsKeyboard ? "Hide Keyboard" : "Show Keyboard",
                   systemImage: showsKeyboard ? "keyboard.chevron.compact.down" : "keyboard") {
                showsKeyboard.toggle()
            }
            ShortcutsMenu(onInput: model.send)
                .disabled(!model.canControl)
            #if DEBUG
            Button("Trackpad Tuning", systemImage: "slider.horizontal.3") { showsTuning = true }
            #endif
        }
    }

    private func statsValues(config: VideoConfig) -> StatsOverlay.Values {
        StatsOverlay.Values(
            config: config, stats: model.stats, agentStats: model.agentStats, roundTrip: model.roundTrip,
            receivedBitrate: model.receivedBitrate, displayedFps: model.displayedFps, inputStats: model.inputStats,
            timeline: model.timeline, network: model.network.kind, constrained: model.network.constrained,
            fellBackToH264: model.fellBackToH264)
    }

    private var inputModeSymbol: String {
        model.inputMode == .trackpad ? "rectangle.and.hand.point.up.left" : "hand.point.up.left"
    }

    /// "View only" when the Mac won't take input, and a lock badge while a password field has focus there.
    @ViewBuilder
    private var inputBanner: some View {
        if let message = viewOnlyMessage {
            Label(message, systemImage: "eye")
                .font(.footnote)
                .padding(.horizontal, 12)
                .padding(.vertical, 6)
                .background(.thinMaterial, in: .capsule)
                .padding(.top, 4)
                .allowsHitTesting(false)
        } else if model.inputStatus?.secureInput == true {
            Label("Secure input on the Mac", systemImage: "lock.fill")
                .font(.footnote)
                .padding(.horizontal, 12)
                .padding(.vertical, 6)
                .background(.thinMaterial, in: .capsule)
                .padding(.top, 4)
                .allowsHitTesting(false)
        }
    }

    private var viewOnlyMessage: String? {
        guard let status = model.inputStatus else { return "View only: the Mac agent doesn't accept input" }
        if status.enabled { return nil }
        switch status.reason {
        case .accessibilityDenied: return "View only: allow Accessibility for Remote Desktop Agent on the Mac"
        case .disabled: return "View only: control is switched off on the Mac"
        default: return "View only"
        }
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

/// Runs `content` in its own body, so the observable state it reads invalidates only this view and not the
/// view that contains it.
private struct Isolated<Content: View>: View {
    @ViewBuilder let content: () -> Content

    var body: some View { content() }
}
