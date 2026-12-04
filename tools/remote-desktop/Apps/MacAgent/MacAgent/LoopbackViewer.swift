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
    /// The viewer's own clipboard (M7): a uniquely named pasteboard standing in for the phone's.
    @State private var viewerPasteboard: MacPasteboard?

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
            if let session, let viewerPasteboard {
                LoopbackClipboardPanel(session: session, pasteboard: viewerPasteboard)
                    .id(ObjectIdentifier(session))
                    .padding([.horizontal, .bottom], 8)
            }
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
                                                     maxVideoHeight: 1200, features: [Capabilities.clipboardFeature]))
        let pair: LoopbackPair
        do {
            pair = try LoopbackPair()
        } catch {
            status = "Identity failed: \(error)"
            return
        }
        // Its own agent on loopback (M3 step 19): the real one listens on Tailscale only and needs pairing.
        // The agent shares the general pasteboard, as the real one does (unless Share Clipboard is off); the
        // viewer has a named one, so a copy in TextEdit arrives in the panel and Send to Mac lands where ⌘V finds it.
        let agentPasteboard = ClipboardSettings.share
            ? MacPasteboard(includesPrivateItems: ClipboardSettings.includesPrivateItems) : nil
        let viewerPasteboard = MacPasteboard(pasteboard: MacPasteboard.uniquelyNamed("loopback-viewer"))
        let agent = Task { try await pair.runScreenAgent(name: "Loopback Agent", clipboard: agentPasteboard) }
        var configuration = ClientSession.Configuration(
            hello: hello, video: StartVideo(codec: "hevc", maxWidth: 1920, maxHeight: 1200, fps: 60))
        configuration.clipboardPolicy = ClipboardPolicy(push: true)
        let session = ClientSession(
            transport: QUICTransport(tls: pair.clientTLS),
            endpoint: Endpoint(host: "127.0.0.1", port: LoopbackPair.viewerPort),
            configuration: configuration, clipboard: viewerPasteboard)
        self.session = session
        self.viewerPasteboard = viewerPasteboard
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
            viewerPasteboard.pasteboard.releaseGlobally()
            if self.session === session {
                self.session = nil
                self.viewerPasteboard = nil
            }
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

/// The phone's clipboard panel (M7-DESIGN §4.4), for the loopback viewer: the viewer's clipboard is a named
/// pasteboard, filled from the text field or with a test image. Shows types and sizes, never contents.
private struct LoopbackClipboardPanel: View {
    let session: ClientSession
    let pasteboard: MacPasteboard
    @State private var available = false
    @State private var fromMac = true
    @State private var draft = ""
    @State private var line = "Clipboard: waiting for the agent"

    var body: some View {
        HStack {
            if available {
                Toggle("From Mac", isOn: $fromMac)
                    .onChange(of: fromMac) { _, push in
                        Task { await session.setClipboardPolicy(ClipboardPolicy(push: push)) }
                    }
                TextField("Viewer clipboard text", text: $draft)
                    .frame(maxWidth: 200)
                Button("Copy to Viewer") { copy(text: draft) }
                    .disabled(draft.isEmpty)
                Button("Copy Test Image") { copy(image: ClipboardSelfTest.testPNG()) }
                Button("Send to Mac", action: send)
                Button("Get Mac Clipboard") { Task { await session.requestClipboard() } }
            }
            Text(line)
                .lineLimit(1)
            Spacer()
        }
        .task {
            for await event in session.clipboardEvents {
                available = true
                line = Self.describe(event)
            }
        }
    }

    /// As a copy on the phone would: the viewer's clipboard changes, nothing is sent.
    private func copy(text: String? = nil, image: Data? = nil) {
        pasteboard.pasteboard.clearContents()
        if let text { pasteboard.pasteboard.setString(text, forType: .string) }
        if let image { pasteboard.pasteboard.setData(image, forType: .png) }
        line = "Viewer clipboard: \(ClipboardContent(text: text, image: image.map { .init(type: .png, data: $0) }).summary)"
    }

    /// The Paste button's send: what the viewer holds, whatever the echo filter says.
    private func send() {
        Task {
            let count = await pasteboard.changeCount()
            switch await pasteboard.read(limits: ClipboardLimits()) {
            case .content(let content, _):
                let result = await session.sendClipboard(content, changeCount: count, force: true)
                line = "Sent \(content.summary): \(result.rawValue)"
            case .empty: line = "Viewer clipboard is empty"
            case .skipped(let skip): line = "Viewer clipboard not sent: \(skip)"
            case .denied: line = "Viewer clipboard could not be read"
            }
        }
    }

    private static func describe(_ event: ClipboardEvent) -> String {
        switch event {
        case .received(let summary): "Got \(summary) from the Mac"
        case .sent(let summary, let result): "Sent \(summary): \(result.rawValue)"
        case .notSent(let skip): "Not sent: \(skip)"
        case .requestFailed(let result): "Get Mac Clipboard: \(result.rawValue)"
        case .status(let status):
            status.canRead && status.reason == nil ? "Mac clipboard: ready"
                : "Mac clipboard: \(status.reason ?? (status.canRead ? "ready" : "unavailable"))"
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
