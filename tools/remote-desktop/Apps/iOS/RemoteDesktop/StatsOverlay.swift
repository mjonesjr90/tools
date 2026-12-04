import RDMedia
import RDProtocol
import RDSession
import SwiftUI

/// What the link is doing (M4-DESIGN §9.2), in two sizes. Compact:
/// `HEVC · 60 fps · 3.1 Mbit/s · 38 ms · direct`. Detailed adds the resolution and scale step, target vs. sent
/// bitrate, round trip, drops, the network, the rate controller's state and reason, and the connect timeline.
/// Against an agent from before M4 (no `agentStats`) it shows what this side measures.
struct StatsOverlay: View {
    struct Values {
        var config: VideoConfig
        var stats: ClientStats?
        var agentStats: AgentStats?
        var roundTrip: RoundTrip?
        var receivedBitrate: Double?
        var displayedFps: Double?
        var inputStats: (sent: UInt32, lag: UInt32)?
        var timeline: ConnectTimeline?
        /// "wifi", "cellular", …, and Low Data Mode, as this device sees its network.
        var network: String?
        var constrained = false
        var fellBackToH264 = false
    }

    let values: Values
    var detailed = false

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(verbatim: compactLine)
            if detailed {
                ForEach(detailLines, id: \.self) { Text(verbatim: $0) }
            }
        }
        .font(.caption.monospacedDigit())
        .foregroundStyle(.white)
        .padding(8)
        .background(.black.opacity(0.5), in: .rect(cornerRadius: 8))
    }

    private var compactLine: String {
        var parts = [Self.codecName(values.config.codec)]
        if let fps = values.displayedFps ?? values.agentStats?.encodedFps {
            parts.append("\(Int(fps.rounded())) fps")
        } else {
            parts.append("\(values.config.fps) fps")
        }
        if let bitrate = values.receivedBitrate ?? values.agentStats.map({ Double($0.sentBitrate) }) {
            parts.append(Self.mbit(bitrate) + " Mbit/s")
        }
        if let latency = values.stats?.latencyMs, latency > 0 {
            parts.append("\(Int(latency.rounded())) ms")
        }
        if let path = values.agentStats?.path, path != .unknown {
            parts.append(path == .relay ? "relay \(values.agentStats?.relayRegion ?? "")".trimmingCharacters(in: .whitespaces) : path.rawValue)
        }
        return parts.joined(separator: " · ")
    }

    private var detailLines: [String] {
        var lines: [String] = []
        let config = values.config
        var size = "\(config.width)×\(config.height) @ \(config.fps)"
        if let native = config.nativeWidth, let nativeHeight = config.nativeHeight {
            size += " of \(native)×\(nativeHeight)"
        }
        if let scale = values.agentStats?.scale, scale != 1 {
            size += " · scale \(scale.formatted(.number.precision(.fractionLength(2))))"
        }
        if values.fellBackToH264 { size += " · HEVC failed" }
        lines.append(size)
        if let agent = values.agentStats {
            var line = "Target \(Self.mbit(Double(agent.targetBitrate))) · sent \(Self.mbit(Double(agent.sentBitrate)))"
            if let received = values.receivedBitrate { line += " · got \(Self.mbit(received))" }
            lines.append(line + " Mbit/s · \(agent.targetFps) fps max")
        }
        var rtt: [String] = []
        if let roundTrip = values.roundTrip { rtt.append("RTT \(Int(roundTrip.smoothedRttMs.rounded())) ms") }
        if let quic = values.agentStats?.transportRttMs { rtt.append("QUIC \(Int(quic.rounded())) ms") }
        if let delay = values.agentStats?.sendDelayMs, delay > 0 { rtt.append("send \(Int(delay.rounded())) ms") }
        if !rtt.isEmpty { lines.append(rtt.joined(separator: " · ")) }
        var drops: [String] = []
        if let stats = values.stats {
            drops.append("dropped \(stats.framesDropped)")
            drops.append("keyframes asked \(stats.keyframeRequests)")
        }
        if let agent = values.agentStats {
            drops.append("refused \(agent.framesSkipped)")
            if agent.framesDroppedByEncoder > 0 { drops.append("encoder \(agent.framesDroppedByEncoder)") }
        }
        if !drops.isEmpty { lines.append(drops.joined(separator: " · ")) }
        if let network = values.network {
            lines.append("Network \(network)" + (values.constrained ? " · Low Data Mode" : ""))
        } else if values.constrained {
            lines.append("Low Data Mode")
        }
        if let agent = values.agentStats, !agent.state.isEmpty {
            lines.append("Rate \(agent.state)" + (agent.reason.map { ": \($0)" } ?? ""))
        }
        if let timeline = values.timeline {
            let points = [timeline.connectedMs, timeline.establishedMs, timeline.configuredMs, timeline.firstFrameMs]
            lines.append("Connect " + points.map { $0.map { "\(Int($0.rounded()))" } ?? "–" }.joined(separator: " / ") + " ms")
        }
        if let input = values.inputStats {
            lines.append("Input \(input.sent) sent · \(input.lag) unapplied")
        }
        return lines
    }

    static func codecName(_ codec: String) -> String {
        switch codec {
        case VideoCodec.hevc.rawValue: "HEVC"
        case VideoCodec.h264.rawValue: "H.264"
        default: codec.uppercased()
        }
    }

    static func mbit(_ bitsPerSecond: Double) -> String {
        (bitsPerSecond / 1_000_000).formatted(.number.precision(.fractionLength(1)))
    }
}

extension StatsOverlay.Values {
    /// The session's values now. Reads the stats, so call it inside the view that shows them (`Isolated`).
    @MainActor
    init(model: SessionModel, config: VideoConfig) {
        self.init(
            config: config, stats: model.stats, agentStats: model.agentStats, roundTrip: model.roundTrip,
            receivedBitrate: model.receivedBitrate, displayedFps: model.displayedFps, inputStats: model.inputStats,
            timeline: model.timeline, network: model.network.kind, constrained: model.network.constrained,
            fellBackToH264: model.fellBackToH264)
    }
}

#Preview("M4 agent") {
    let config = VideoConfig(codec: "hevc", width: 2034, height: 1326, fps: 60, bitrate: 6_000_000, displayID: 1,
                             displayWidthPoints: 1512, displayHeightPoints: 982, nativeWidth: 3024, nativeHeight: 1964)
    let agent = AgentStats(targetBitrate: 6_000_000, sentBitrate: 3_100_000, encodedFps: 58, targetFps: 60,
                           framesSkipped: 12, sendDelayMs: 9, scale: 1, path: .direct, state: "steady",
                           transportRttMs: 35, reason: "probe")
    VStack(alignment: .leading, spacing: 12) {
        StatsOverlay(values: .init(config: config, agentStats: agent, receivedBitrate: 3_050_000, displayedFps: 59.6))
        StatsOverlay(values: .init(config: config, agentStats: agent, receivedBitrate: 3_050_000, displayedFps: 59.6,
                                   inputStats: (120, 2),
                                   timeline: ConnectTimeline(connectedMs: 110, establishedMs: 160, configuredMs: 380,
                                                             firstFrameMs: 420),
                                   network: "wifi"),
                     detailed: true)
    }
    .padding()
    .background(.gray)
}

#Preview("M3 agent") {
    let config = VideoConfig(width: 2034, height: 1326, fps: 60, bitrate: 11_000_000, displayID: 1)
    StatsOverlay(values: .init(config: config, receivedBitrate: 8_400_000, displayedFps: 60), detailed: true)
        .padding()
        .background(.gray)
}
