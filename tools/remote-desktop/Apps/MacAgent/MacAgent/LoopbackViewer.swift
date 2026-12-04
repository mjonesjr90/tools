#if DEBUG
import AVFoundation
import RDMedia
import RDProtocol
import RDSecurity
import RDSession
import RDTransport
import SwiftUI

/// Debug-only window that runs the real client pipeline against this Mac's own agent
/// (M1-DESIGN §6.3): capture → encode → QUIC → reorder → decode → display, no phone needed.
struct LoopbackViewer: View {
    static let windowID = "loopback-viewer"
    static var openAtLaunch: Bool { UserDefaults.standard.bool(forKey: "rd.openLoopbackViewer") }

    @State private var status = "Press Connect to stream this Mac to itself"
    @State private var stats: ClientStats?
    @State private var runTask: Task<Void, Never>?
    @State private var session: ClientSession?
    @State private var layer = AVSampleBufferDisplayLayer()

    var body: some View {
        VStack(spacing: 0) {
            LayerView(layer: layer)
                .background(.black)
            HStack {
                Text(status)
                Spacer()
                if let stats {
                    Text(String(format: "%.1f ms capture→enqueue · %.1f ms RTT · %llu shown · %llu KB",
                                stats.latencyMs, stats.rttMs, stats.framesDisplayed, stats.bytesReceived / 1024))
                        .monospacedDigit()
                }
                Button(session == nil ? "Connect" : "Disconnect", action: toggle)
            }
            .padding(8)
        }
        .frame(minWidth: 640, minHeight: 440)
        .onDisappear { stop() }
        .task {
            guard Self.openAtLaunch, session == nil else { return }
            try? await Task.sleep(for: .seconds(2))   // let the agent's listener come up
            start()
        }
    }

    private func toggle() {
        if session == nil { start() } else { stop() }
    }

    private func start() {
        let hello = Hello(deviceName: "Loopback Viewer", deviceModel: "Mac", appVersion: "debug",
                          capabilities: Capabilities(videoCodecs: ["hevc", "h264"], maxVideoWidth: 1920,
                                                     maxVideoHeight: 1200))
        let pair: LoopbackPair
        do {
            pair = try LoopbackPair()
        } catch {
            status = "Identity failed: \(error)"
            return
        }
        // Its own agent on loopback (M3 step 19): the real one listens on Tailscale only and needs pairing.
        let agent = Task { try await pair.runScreenAgent(name: "Loopback Agent") }
        let session = ClientSession(
            transport: QUICTransport(tls: pair.clientTLS),
            endpoint: Endpoint(host: "127.0.0.1", port: LoopbackPair.viewerPort),
            configuration: .init(hello: hello, video: StartVideo(codec: "hevc", maxWidth: 1920, maxHeight: 1200, fps: 60)))
        self.session = session
        let sink = VideoDisplaySink(layer: layer)
        layer.videoGravity = .resizeAspect
        runTask = Task { @MainActor in
            let display = Task { @MainActor in
                for await frame in session.frames {
                    switch sink.enqueue(frame) {
                    case .displayed: await session.noteDisplayed(frame)
                    case .needsKeyframe: await session.requestKeyframe(.decodeError)
                    }
                }
            }
            let statsTask = Task { @MainActor in
                for await stats in session.stats { self.stats = stats }
            }
            let events = Task { @MainActor in
                for await event in session.events {
                    if case .state(let state) = event { status = Self.describe(state) }
                }
            }
            try? await Task.sleep(for: .milliseconds(300))   // let the loopback agent's listener come up
            let reason = await session.run()
            agent.cancel()
            _ = await (display.value, statsTask.value, events.value)
            status = "Ended: \(reason)"
            if self.session === session { self.session = nil }
        }
    }

    private func stop() {
        guard let session else { return }
        self.session = nil
        Task { await session.stop() }
    }

    private static func describe(_ state: ClientSession.State) -> String {
        switch state {
        case .idle: "Idle"
        case .connecting: "Connecting…"
        case .handshaking: "Handshaking…"
        case .ready: "Connected"
        case .startingVideo: "Starting video…"
        case .streaming(_, let config): "Streaming \(config.width)×\(config.height) @ \(config.fps) fps"
        case .ended(let reason): "Ended: \(reason)"
        }
    }
}

/// Debug only: `-rd.selfTest YES` streams from this agent to itself for a few seconds without any
/// window and logs what arrived (subsystem `com.malcomjones.remotedesktop.agent`, category `selftest`).
enum LoopbackSelfTest {
    static var isRequested: Bool { UserDefaults.standard.bool(forKey: "rd.selfTest") }

    /// `-rd.selfTestCodec h264` (default hevc), `-rd.selfTestLink wifi|5g|5g-poor|relay` (default unlimited),
    /// `-rd.selfTestSeconds N` (default 5), `-rd.selfTestReconnect YES` (a second session right after the first,
    /// against a warm capture; each logs its connect timeline).
    static func run() async {
        let defaults = UserDefaults.standard
        let codec = defaults.string(forKey: "rd.selfTestCodec") ?? "hevc"
        let linkName = defaults.string(forKey: "rd.selfTestLink") ?? "unlimited"
        let link = links[linkName] ?? .unlimited
        let seconds = max(1, defaults.integer(forKey: "rd.selfTestSeconds") == 0 ? 5 : defaults.integer(forKey: "rd.selfTestSeconds"))
        let reconnect = defaults.bool(forKey: "rd.selfTestReconnect")
        let log = SelfTestLog()
        try? await Task.sleep(for: .seconds(2))
        let hello = Hello(deviceName: "Self Test", deviceModel: "Mac", appVersion: "debug",
                          capabilities: Capabilities(videoCodecs: ["hevc", "h264"], maxVideoWidth: 1920,
                                                     maxVideoHeight: 1200,
                                                     features: [Capabilities.agentStatsFeature]))
        let pair: LoopbackPair
        do {
            pair = try LoopbackPair()
        } catch {
            log.write("RESULT fail identity: \(error)")
            return
        }
        let agent = Task {
            try await pair.runScreenAgent(name: "Self Test Agent", link: link,
                                          warmWindow: reconnect ? .seconds(20) : .zero) { stats in
                log.write(String(format: "rate target=%.2f sent=%.2f Mbit/s fps=%.0f/%d scale=%.2f state=%@ %@",
                                 Double(stats.targetBitrate) / 1e6, Double(stats.sentBitrate) / 1e6,
                                 stats.encodedFps, stats.targetFps, stats.scale, stats.state, stats.reason ?? ""))
            }
        }
        try? await Task.sleep(for: .milliseconds(300))
        for round in 1...(reconnect ? 2 : 1) {
            let session = ClientSession(
                transport: QUICTransport(tls: pair.clientTLS),
                endpoint: Endpoint(host: "127.0.0.1", port: LoopbackPair.viewerPort),
                configuration: .init(hello: hello, video: StartVideo(codec: codec, maxWidth: 1920, maxHeight: 1200, fps: 60)))
            let frames = Task {
                var count = 0, keyframes = 0, bytes = 0
                for await frame in session.frames {
                    count += 1
                    if frame.isKeyframe { keyframes += 1 }
                    bytes += frame.payload.count
                    await session.noteDisplayed(frame)
                }
                return (count, keyframes, bytes)
            }
            let events = Task {
                for await event in session.events {
                    log.write("client \(event)")
                }
            }
            let run = Task { await session.run() }
            try? await Task.sleep(for: .seconds(seconds))
            let stats = await session.videoStats
            let timeline = await session.timeline
            await session.stop()
            let reason = await run.value
            let (count, keyframes, bytes) = await frames.value
            await events.value
            if reconnect {
                let ms = { (value: Double?) in value.map { String(format: "%.0f", $0) } ?? "-" }
                log.write("timeline round=\(round) connected=\(ms(timeline.connectedMs)) "
                          + "established=\(ms(timeline.establishedMs)) configured=\(ms(timeline.configuredMs)) "
                          + "firstFrame=\(ms(timeline.firstFrameMs)) ms")
            }
            guard round == (reconnect ? 2 : 1) else { continue }
            agent.cancel()
            log.write(
                "RESULT frames=\(count) keyframes=\(keyframes) KB=\(bytes / 1024) fps≈\(count / seconds) "
                    + "latencyMs=\(stats.latencyMs) end=\(reason) codec=\(codec) link=\(linkName)")
        }
        // After the video RESULT line, so the deploy check does not wait for it (M7).
        await ClipboardSelfTest.run()
    }

    static let links: [String: ThrottledTransport.Link] = [
        "wifi": .wifi, "5g": .goodCellular, "5g-poor": .poorCellular, "relay": .relay,
    ]
}

/// Appends lines to `~/Library/Application Support/RemoteDesktopAgent/selftest.log`.
struct SelfTestLog: Sendable {
    let url = URL.applicationSupportDirectory.appending(path: "RemoteDesktopAgent/selftest.log")

    func write(_ line: String) {
        let data = Data("\(Date.now.formatted(.iso8601)) \(line)\n".utf8)
        if let handle = try? FileHandle(forWritingTo: url) {
            handle.seekToEndOfFile()
            handle.write(data)
            try? handle.close()
        } else {
            try? data.write(to: url)
        }
    }
}

private struct LayerView: NSViewRepresentable {
    let layer: AVSampleBufferDisplayLayer

    func makeNSView(context: Context) -> NSView {
        let view = NSView()
        view.wantsLayer = true
        view.layer = CALayer()
        layer.frame = view.bounds
        layer.autoresizingMask = [.layerWidthSizable, .layerHeightSizable]
        view.layer?.addSublayer(layer)
        return view
    }

    func updateNSView(_ nsView: NSView, context: Context) {}
}
#endif
