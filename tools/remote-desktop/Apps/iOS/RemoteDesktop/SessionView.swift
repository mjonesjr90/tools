import RDProtocol
import RDSession
import SwiftUI

/// M1 step 9 (go/no-go gate): connection state and round-trip time. Video lands here in step 18.
struct SessionView: View {
    let model: SessionModel
    let reconnect: () -> Void
    let close: () -> Void

    var body: some View {
        if case .streaming(let agentName, let config) = model.phase {
            streaming(agentName: agentName, config: config)
        } else {
            status
        }
    }

    /// The Mac's screen, full screen, with a small stats overlay. Input arrives in M2.
    private func streaming(agentName: String, config: VideoConfig) -> some View {
        NavigationStack {
            VideoDisplayView(layer: model.displayLayer)
                .ignoresSafeArea()
                .overlay(alignment: .bottomLeading) {
                    StatsOverlay(config: config, stats: model.stats, roundTrip: model.roundTrip)
                        .padding()
                }
                .navigationTitle(agentName)
                .navigationBarTitleDisplayMode(.inline)
                .toolbarBackground(.hidden, for: .navigationBar)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("Disconnect", systemImage: "xmark", role: .close, action: close)
                    }
                }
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

private struct StatsOverlay: View {
    let config: VideoConfig
    let stats: ClientStats?
    let roundTrip: RoundTrip?

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(verbatim: "\(config.width)×\(config.height) · \(config.fps) fps · H.264")
            if let roundTrip {
                Text("RTT \(roundTrip.smoothedRttMs, format: .number.precision(.fractionLength(0))) ms")
            }
            if let stats {
                Text("Latency \(stats.latencyMs, format: .number.precision(.fractionLength(0))) ms · \(stats.framesDisplayed) frames")
            }
        }
        .font(.caption.monospacedDigit())
        .foregroundStyle(.white)
        .padding(8)
        .background(.black.opacity(0.5), in: .rect(cornerRadius: 8))
    }
}
