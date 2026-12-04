import AVFoundation
import Foundation
import Observation
import OSLog
import RDInput
import RDMedia
import RDProtocol
import RDSecurity
import RDSession
import RDTransport
import UIKit

/// Owns one `ClientSession` and mirrors its state for the UI (M1-DESIGN §5.3).
@MainActor @Observable
final class SessionModel {
    enum Phase: Equatable {
        case idle
        case connecting
        case handshaking
        case connected(agentName: String, version: UInt16)
        case streaming(agentName: String, VideoConfig)
        case ended(String)
    }

    /// How touches on the picture are read (M2-DESIGN §4.2). Persisted; trackpad by default.
    enum InputMode: String, CaseIterable, Identifiable {
        case trackpad
        case direct
        var id: Self { self }
    }

    private(set) var phase: Phase = .idle
    var inputMode: InputMode = InputMode(rawValue: UserDefaults.standard.string(forKey: "rd.inputMode") ?? "") ?? .trackpad {
        didSet {
            UserDefaults.standard.set(inputMode.rawValue, forKey: "rd.inputMode")
            if oldValue != inputMode { send(.releaseAll) }
        }
    }
    /// Whether the Mac accepts input, and why not. `nil` until the agent says (or if it predates M2).
    private(set) var inputStatus: InputStatus?
    /// Latest cursor report; drawn locally from M4 on. Not observed: it changes at touch rate.
    @ObservationIgnored private(set) var cursor: CursorReport?
    /// Set when the Mac could not start video; the session stays connected so Retry needs no reconnect.
    private(set) var videoFailed: VideoFailed?
    /// Maps view points on the picture to normalized Mac display coordinates (direct touch, M4 cursor).
    private(set) var viewport = ViewportMapping(videoSize: CGSize(width: 16, height: 10), viewSize: .zero)
    /// Input events handed to the session. Not observed: it changes at touch rate.
    @ObservationIgnored private(set) var inputEventsSent = 0
    /// For the stats overlay, refreshed with the video stats (1 Hz): wire events sent and how many the Mac
    /// has not applied yet (`inputSeq - ackSeq`).
    private(set) var inputStats: (sent: UInt32, lag: UInt32)?
    var trackpadConfiguration: TrackpadConfiguration = SessionModel.loadTrackpadConfiguration() {
        didSet { SessionModel.saveTrackpadConfiguration(trackpadConfiguration) }
    }
    private(set) var roundTrip: RoundTrip?
    private(set) var endpoint: Endpoint?
    /// The paired Mac of the current or last session.
    private(set) var host: PairedHost?
    /// Called with the host's ID when it connected, and when the Mac no longer accepts this device or isn't the
    /// Mac that was paired (`HostStore` records both).
    @ObservationIgnored var onConnected: (String) -> Void = { _ in }
    @ObservationIgnored var onNeedsPairing: (String) -> Void = { _ in }
    @ObservationIgnored private var identity: TLSIdentity?
    @ObservationIgnored private var fps = 60
    private(set) var stats: ClientStats?
    /// The agent's side of the link (M4), once a second from an agent that sends it; `nil` from an M3 agent.
    private(set) var agentStats: AgentStats?
    /// How long this session took to connect and show its first frame, refreshed with the stats.
    private(set) var timeline: ConnectTimeline?
    /// Measured on this side from the stats: video bits and frames per second over the last interval.
    private(set) var receivedBitrate: Double?
    private(set) var displayedFps: Double?
    @ObservationIgnored private var lastStatsSample: (stats: ClientStats, at: ContinuousClock.Instant)?
    /// How much the stats overlay shows. Persisted.
    var statsDisplay: SessionSettings.StatsDisplay = SessionSettings.statsDisplay {
        didSet { SessionSettings.statsDisplay = statsDisplay }
    }
    /// HEVC failed to decode repeatedly in this session, so it was asked for H.264 (M4-DESIGN §13 R4).
    private(set) var fellBackToH264 = false
    @ObservationIgnored private var decodeFailures: [ContinuousClock.Instant] = []
    @ObservationIgnored private let log = Logger(subsystem: "com.malcomjones.remotedesktop", category: "session")

    /// The layer the video is drawn into; `VideoDisplayView` hosts it.
    let displayLayer = AVSampleBufferDisplayLayer()
    @ObservationIgnored private lazy var sink = VideoDisplaySink(layer: displayLayer)

    private var session: ClientSession?
    private var lastVideoRequest: StartVideo?
    /// The 400 ms wait before the video box follows the view (M4-DESIGN §6).
    @ObservationIgnored private var videoUpdateTask: Task<Void, Never>?
    private var runTask: Task<Void, Never>?
    /// Set when the app went to the background mid-session, so it reconnects on return.
    private var resumeOnForeground = false

    var isActive: Bool {
        switch phase {
        case .connecting, .handshaking, .connected, .streaming: true
        case .idle, .ended: false
        }
    }

    /// Connects to a paired Mac: mutual TLS with this device's identity, pinned to the Mac's fingerprint,
    /// trying its addresses in order (M3-DESIGN §7.2).
    func connect(to host: PairedHost, identity: TLSIdentity, fps: Int) {
        disconnect()
        self.host = host
        self.identity = identity
        self.fps = fps
        endpoint = host.endpoints.first
        roundTrip = nil
        stats = nil
        agentStats = nil
        timeline = nil
        receivedBitrate = nil
        displayedFps = nil
        lastStatsSample = nil
        fellBackToH264 = false
        decodeFailures = []
        phase = .connecting
        inputStatus = nil
        cursor = nil
        videoFailed = nil
        inputEventsSent = 0
        inputStats = nil
        sink.flush(removingImage: true)

        let device = UIDevice.current
        let codecs = SessionSettings.videoCodecs
        let hello = Hello(
            deviceName: device.name, deviceModel: device.model,
            appVersion: Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0",
            capabilities: Capabilities(videoCodecs: codecs, maxVideoWidth: 3840, maxVideoHeight: 2160, maxFps: fps,
                                      features: [Capabilities.inputFeature, Capabilities.agentStatsFeature]))
        // The Mac's native size isn't known yet: ask for the view's pixels (the session is full screen), long
        // side first. Once the first `videoConfig` says what the display is, the box becomes the picture (§6).
        if !viewport.viewSize.isUsable { viewport.viewSize = Self.screenBounds }
        let (maxWidth, maxHeight) = VideoSizePolicy.box(
            viewSize: viewport.viewSize, screenScale: Self.screenScale, zoom: 1, native: nil)
        // An agent from before M4 ignores `codec` and sends H.264; the sink follows whatever arrives.
        let request = StartVideo(codec: codecs[0], maxWidth: maxWidth, maxHeight: maxHeight, fps: fps)
        lastVideoRequest = request
        let session = ClientSession(
            transport: QUICTransport(tls: .client(identity: identity, pinning: host.fingerprint)),
            endpoints: host.endpoints,
            configuration: .init(hello: hello, video: request))
        self.session = session

        runTask = Task { [weak self] in
            let events = Task { @MainActor [weak self] in
                for await event in session.events {
                    self?.handle(event)
                }
            }
            let display = Task { @MainActor [weak self] in
                for await frame in session.frames {
                    guard let self, self.session === session else { continue }
                    let wasShowing = !self.sink.isAwaitingKeyframe
                    switch self.sink.enqueue(frame) {
                    case .displayed: await session.noteDisplayed(frame)
                    case .needsKeyframe:
                        // A stream that was decoding broke (not one still waiting for its keyframe).
                        if wasShowing { self.noteDecodeFailure(of: frame.codec) }
                        await session.requestKeyframe(.decodeError)
                    }
                }
            }
            let stats = Task { @MainActor [weak self] in
                for await stats in session.stats {
                    self?.noteStats(stats)
                    let sent = session.inputSeq
                    if sent > 0 {
                        let acked = self?.cursor?.ackSeq ?? 0
                        self?.inputStats = (sent, sent >= acked ? sent - acked : 0)
                    }
                    let timeline = await session.timeline
                    self?.timeline = timeline
                }
            }
            let agentStats = Task { @MainActor [weak self] in
                for await stats in session.agentStats {
                    self?.agentStats = stats
                }
            }
            let reason = await session.run()
            _ = await (events.value, display.value, stats.value, agentStats.value)
            guard let self, self.session === session else { return }
            self.phase = .ended(Self.describe(reason))
            self.session = nil
            switch reason {
            case .notPaired, .agentIdentityMismatch, .peerSaidBye(Bye.revoked): self.onNeedsPairing(host.id)
            default: break
            }
        }
    }

    /// True when the Mac accepts input. View-only otherwise (no Accessibility, control switched off, or an M1 agent).
    /// `VideoConfig.epoch` of the picture on screen.
    var videoEpoch: UInt8 {
        if case .streaming(_, let config) = phase { return config.epoch }
        return 0
    }

    var canControl: Bool {
        guard case .streaming = phase else { return false }
        return inputStatus?.enabled ?? false
    }

    /// Hands one event to the session. Never waits: touch handlers call this on the main actor.
    func send(_ event: InputEvent) {
        guard let session else { return }
        session.sendInput(event)
        inputEventsSent += 1
    }

    /// The size of the view the picture is aspect-fitted into. The video box follows 400 ms after it settles.
    func setViewSize(_ size: CGSize) {
        guard size != viewport.viewSize, size.isUsable else { return }
        viewport.viewSize = size
        scheduleVideoUpdate()
    }

    /// Re-requests video 400 ms after the last call if the box (or anything else in the request) should change.
    private func scheduleVideoUpdate() {
        videoUpdateTask?.cancel()
        videoUpdateTask = Task { [weak self] in
            do { try await Task.sleep(for: .milliseconds(400)) } catch { return }
            self?.updateVideoRequest()
        }
    }

    /// What `StartVideo` should say now: one video pixel per device pixel of the picture as shown (§6).
    private func desiredVideoRequest(from base: StartVideo, config: VideoConfig?) -> StartVideo {
        var request = base
        let native = config.flatMap { config in
            config.nativeWidth.flatMap { width in config.nativeHeight.map { (width: width, height: $0) } }
        }
        guard viewport.viewSize.isUsable else { return request }
        let box = VideoSizePolicy.box(viewSize: viewport.viewSize, screenScale: Self.screenScale, zoom: 1, native: native)
        request.maxWidth = box.maxWidth
        request.maxHeight = box.maxHeight
        return request
    }

    private func updateVideoRequest() {
        guard let session, let last = lastVideoRequest, case .streaming(_, let config) = phase else { return }
        let desired = desiredVideoRequest(from: last, config: config)
        guard desired != last else { return }
        lastVideoRequest = desired
        // A box that gives the same picture needs no restart: the agent fits its display into the box.
        var same = desired
        (same.maxWidth, same.maxHeight) = (last.maxWidth, last.maxHeight)
        if same == last, let native = config.nativeWidth, let nativeHeight = config.nativeHeight,
            Self.fit(native: (native, nativeHeight), box: (desired.maxWidth, desired.maxHeight))
                == Self.fit(native: (native, nativeHeight), box: (last.maxWidth, last.maxHeight)) {
            return
        }
        log.notice("video box \(desired.maxWidth, privacy: .public)×\(desired.maxHeight, privacy: .public)")
        Task { await session.requestVideo(desired) }
    }

    /// What the agent makes of a box: its display's pixels scaled to fit, even sizes (as `ScreenVideoSource.fit`).
    private static func fit(native: (Int, Int), box: (Int, Int)) -> [Int] {
        let scale = min(1, Double(box.0) / Double(native.0), Double(box.1) / Double(native.1))
        return [max(2, Int(Double(native.0) * scale) & ~1), max(2, Int(Double(native.1) * scale) & ~1)]
    }

    /// Asks the Mac to start video again after `videoFailed`.
    func retryVideo() {
        guard let session, let video = lastVideoRequest else { return }
        videoFailed = nil
        Task { await session.requestVideo(video) }
    }

    func disconnect() {
        videoUpdateTask?.cancel()
        guard let session else { return }
        session.sendInput(.releaseAll)
        self.session = nil
        runTask = nil
        phase = .idle
        Task { await session.stop() }
    }

    func didEnterBackground() {
        resumeOnForeground = isActive
        disconnect()
    }

    func didBecomeActive() {
        guard resumeOnForeground else { return }
        resumeOnForeground = false
        reconnect()
    }

    /// Connects again to the last host.
    func reconnect() {
        guard let host, let identity else { return }
        connect(to: host, identity: identity, fps: fps)
    }

    private func handle(_ event: ClientSession.Event) {
        switch event {
        case .roundTrip(let roundTrip):
            self.roundTrip = roundTrip
        case .state(.connecting):
            phase = .connecting
        case .state(.handshaking):
            phase = .handshaking
        case .state(.ready(let ack)), .state(.startingVideo(let ack)):
            if case .handshaking = phase, let host { onConnected(host.id) }
            phase = .connected(agentName: ack.agentName, version: ack.version)
            if let session { Task { self.endpoint = await session.connectedEndpoint ?? self.endpoint } }
        case .state(.streaming(let ack, let config)):
            phase = .streaming(agentName: ack.agentName, config)
            videoFailed = nil
            viewport.videoSize = CGSize(width: config.width, height: config.height)
            // The first config says how large the Mac's display is: the box can become the picture.
            scheduleVideoUpdate()
        case .inputStatus(let status):
            inputStatus = status
            if let ms = status.doubleClickMs, ms > 0 {
                trackpadConfiguration.doubleClickInterval = TimeInterval(ms) / 1000
            }
        case .cursor(let report):
            cursor = report
        case .videoFailed(let failure):
            videoFailed = failure
        case .state(.ended(let reason)):
            phase = .ended(Self.describe(reason))
        case .state(.idle):
            break
        }
    }

    /// Received bitrate and displayed frame rate from two successive stats.
    private func noteStats(_ new: ClientStats) {
        let now = ContinuousClock.now
        if let (old, at) = lastStatsSample, new.bytesReceived >= old.bytesReceived,
            new.framesDisplayed >= old.framesDisplayed {
            let seconds = (now - at) / .seconds(1)
            if seconds > 0.2 {
                receivedBitrate = Double(new.bytesReceived - old.bytesReceived) * 8 / seconds
                displayedFps = Double(new.framesDisplayed - old.framesDisplayed) / seconds
            }
        }
        lastStatsSample = (new, now)
        stats = new
    }

    /// HEVC that breaks three times in five seconds is given up for this session (M4-DESIGN §13 R4): the
    /// stream is asked for again as H.264.
    private func noteDecodeFailure(of codec: VideoCodec) {
        guard codec == .hevc, !fellBackToH264, let session, var request = lastVideoRequest else { return }
        let now = ContinuousClock.now
        decodeFailures = decodeFailures.filter { now - $0 < .seconds(5) } + [now]
        log.notice("HEVC decode failure \(self.decodeFailures.count, privacy: .public) in 5 s")
        guard decodeFailures.count >= 3 else { return }
        fellBackToH264 = true
        decodeFailures = []
        request.codec = VideoCodec.h264.rawValue
        lastVideoRequest = request
        log.notice("HEVC keeps failing to decode: asking for H.264")
        Task { await session.requestVideo(request) }
    }

    private static func loadTrackpadConfiguration() -> TrackpadConfiguration {
        var configuration = TrackpadConfiguration()
        if let natural = UserDefaults.standard.object(forKey: "rd.naturalScrolling") as? Bool {
            configuration.naturalScrolling = natural
        }
        return configuration
    }

    private static func saveTrackpadConfiguration(_ configuration: TrackpadConfiguration) {
        UserDefaults.standard.set(configuration.naturalScrolling, forKey: "rd.naturalScrolling")
    }

    private static var screen: UIScreen? {
        UIApplication.shared.connectedScenes.compactMap { ($0 as? UIWindowScene)?.screen }.first
    }

    /// Device pixels per point (§6: `nativeScale`, which is what the panel really has).
    private static var screenScale: CGFloat { screen?.nativeScale ?? 3 }

    /// The session view's size before it has laid out: it is full screen.
    private static var screenBounds: CGSize {
        let size = screen?.bounds.size ?? .zero
        return size.isUsable ? size : CGSize(width: 1280, height: 800)
    }

    private static func describe(_ reason: SessionEndReason) -> String {
        switch reason {
        case .stopped: "Disconnected"
        case .peerSaidBye(Bye.revoked): "This Mac revoked this device. Pair again to connect."
        case .peerSaidBye(let message): message.isEmpty ? "The Mac ended the session" : "The Mac ended the session: \(message)"
        case .rejected(let reject) where reject.code == .busy: "The Mac already has a viewer"
        case .rejected(let reject): "Refused (\(reject.code.rawValue)) \(reject.message)"
        case .timedOut: "The Mac didn't answer in time"
        case .connectFailed(let message): "Couldn't connect: \(message)"
        case .connectionLost: "Connection lost"
        // QUIC can't tell a refused certificate from another early close, so this also covers a paired device
        // refused for other reasons (not on the tailnet, Tailscale identity check).
        case .notPaired: "This Mac did not accept this device. If it was revoked, pair again."
        case .agentIdentityMismatch: "This is not the Mac you paired with. Nothing was sent to it."
        }
    }
}

private extension CGSize {
    var isUsable: Bool { width > 0 && height > 0 && width.isFinite && height.isFinite }
}
