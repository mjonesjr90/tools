import AVFoundation
import Foundation
import Observation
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
    private(set) var viewport = ViewportMapping(videoSize: CGSize(width: 16, height: 10), viewSize: CGSize(width: 16, height: 10))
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

    /// The layer the video is drawn into; `VideoDisplayView` hosts it.
    let displayLayer = AVSampleBufferDisplayLayer()
    @ObservationIgnored private lazy var sink = VideoDisplaySink(layer: displayLayer)

    private var session: ClientSession?
    private var lastVideoRequest: StartVideo?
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
        phase = .connecting
        inputStatus = nil
        cursor = nil
        videoFailed = nil
        inputEventsSent = 0
        inputStats = nil
        sink.flush(removingImage: true)

        let device = UIDevice.current
        let hello = Hello(
            deviceName: device.name, deviceModel: device.model,
            appVersion: Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0",
            capabilities: Capabilities(maxVideoWidth: 3840, maxVideoHeight: 2160, maxFps: fps,
                                      features: [Capabilities.inputFeature]))
        // Ask for the screen's native pixel size, long side first: the Mac's display is landscape and the
        // agent fits it inside this box.
        let (maxWidth, maxHeight) = Self.nativeVideoBox()
        lastVideoRequest = StartVideo(maxWidth: maxWidth, maxHeight: maxHeight, fps: fps)
        let session = ClientSession(
            transport: QUICTransport(tls: .client(identity: identity, pinning: host.fingerprint)),
            endpoints: host.endpoints,
            configuration: .init(hello: hello, video: StartVideo(maxWidth: maxWidth, maxHeight: maxHeight, fps: fps)))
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
                    switch self.sink.enqueue(frame) {
                    case .displayed: await session.noteDisplayed(frame)
                    case .needsKeyframe: await session.requestKeyframe(.decodeError)
                    }
                }
            }
            let stats = Task { @MainActor [weak self] in
                for await stats in session.stats {
                    self?.stats = stats
                    let sent = session.inputSeq
                    if sent > 0 {
                        let acked = self?.cursor?.ackSeq ?? 0
                        self?.inputStats = (sent, sent >= acked ? sent - acked : 0)
                    }
                }
            }
            let reason = await session.run()
            _ = await (events.value, display.value, stats.value)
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

    /// The size of the view the picture is aspect-fitted into.
    func setViewSize(_ size: CGSize) {
        guard size != viewport.viewSize, size.width > 0, size.height > 0 else { return }
        viewport.viewSize = size
    }

    /// Asks the Mac to start video again after `videoFailed`.
    func retryVideo() {
        guard let session, let video = lastVideoRequest else { return }
        videoFailed = nil
        Task { await session.requestVideo(video) }
    }

    func disconnect() {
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

    private static func nativeVideoBox() -> (Int, Int) {
        let screen = UIApplication.shared.connectedScenes.compactMap { ($0 as? UIWindowScene)?.screen }.first
        guard let size = screen?.nativeBounds.size, size.width > 0 else { return (1920, 1200) }
        return (Int(max(size.width, size.height)), Int(min(size.width, size.height)))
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
