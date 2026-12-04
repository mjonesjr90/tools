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
            updateFollowing()
        }
    }
    /// Whether the Mac accepts input, and why not. `nil` until the agent says (or if it predates M2).
    private(set) var inputStatus: InputStatus?
    /// Latest cursor report; drawn locally from M4 on. Not observed: it changes at touch rate.
    @ObservationIgnored private(set) var cursor: CursorReport?
    /// Set when the Mac could not start video; the session stays connected so Retry needs no reconnect.
    private(set) var videoFailed: VideoFailed?
    /// Pinch-zoom and panning (M4-DESIGN §7). Its `mapping` is `viewport`.
    private(set) var viewportController: ViewportController = {
        var controller = ViewportController()
        controller.setSizes(video: CGSize(width: 16, height: 10), view: .zero)
        return controller
    }() {
        didSet {
            if viewportController.isZoomed != isZoomed { isZoomed = viewportController.isZoomed }
        }
    }
    /// Maps view points on the picture to normalized Mac display coordinates (direct touch, M4 cursor), and
    /// places the picture.
    var viewport: ViewportMapping { viewportController.mapping }
    /// Stored apart from `viewportController`, which changes on every layout and pan: the toolbar reads this,
    /// and reading the controller would rebuild the toolbar (and flicker an open menu) at that rate.
    private(set) var isZoomed = false
    /// Pans the zoomed picture after the pointer in trackpad mode, every display frame.
    @ObservationIgnored private lazy var followTicker = FrameTicker { [weak self] in self?.followCursor() }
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

    // MARK: Reconnect and background (M4-DESIGN §8)

    /// The stream shown on screen, kept while reconnecting or resuming so the last frame stays up.
    struct ShownStream: Equatable {
        var agentName: String
        var config: VideoConfig
    }
    @ObservationIgnored private var lastStream: ShownStream?
    /// "Reconnecting…" or "Resuming…" while the last frame is held on screen; `nil` otherwise.
    private(set) var badge: String?
    @ObservationIgnored private var reconnectPolicy = ReconnectPolicy()
    /// When the working session was lost; `nil` while streaming or before the first stream.
    @ObservationIgnored private var lostAt: ContinuousClock.Instant?
    @ObservationIgnored private var reconnectTask: Task<Void, Never>?
    /// The agent's features, from its hello ack (`"stopVideo"` decides how backgrounding works).
    @ObservationIgnored private var agentFeatures: [String] = []
    @ObservationIgnored private var isInForeground = true
    /// Video was stopped for the background; the connection is being kept.
    @ObservationIgnored private var pausedInBackground = false
    @ObservationIgnored private var backgroundTask: UIBackgroundTaskIdentifier = .invalid
    @ObservationIgnored private var backgroundTimer: Task<Void, Never>?
    /// How long the connection is kept in the background with video stopped (§8 piece 4).
    private static let backgroundHold: Duration = .seconds(20)

    // MARK: Network (M4-DESIGN §8, §11 Q3)

    /// The kind of network this device is on, from `NWPathMonitor`.
    private(set) var network = NetworkKind.Status()
    @ObservationIgnored private var networkTask: Task<Void, Never>?

    // MARK: Clipboard (M7-DESIGN §4.4)

    /// Clipboard sharing with the Mac. Its state is read only by the clipboard control's own views.
    let clipboard = SessionClipboard()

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
        fellBackToH264 = false
        lastVideoRequest = nil
        lastStream = nil
        reconnectPolicy = ReconnectPolicy()
        lostAt = nil
        phase = .connecting
        viewportController.reset()
        sink.flush(removingImage: true)
        startNetworkMonitor()
        clipboard.baseline()
        startSession()
    }

    /// Starts a session with the current host: the first one, or one that reconnects. The picture on screen
    /// stays until the new session's first keyframe replaces it.
    private func startSession() {
        guard let host, let identity else { return }
        reconnectTask?.cancel()
        reconnectTask = nil
        roundTrip = nil
        stats = nil
        agentStats = nil
        timeline = nil
        receivedBitrate = nil
        displayedFps = nil
        lastStatsSample = nil
        decodeFailures = []
        inputStatus = nil
        cursor = nil
        videoFailed = nil
        inputEventsSent = 0
        inputStats = nil
        agentFeatures = []
        pausedInBackground = false
        sink.flush()

        let device = UIDevice.current
        let codecs = SessionSettings.videoCodecs
        let hello = Hello(
            deviceName: device.name, deviceModel: device.model,
            appVersion: Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0",
            capabilities: Capabilities(videoCodecs: codecs, maxVideoWidth: 3840, maxVideoHeight: 2160, maxFps: fps,
                                      features: [Capabilities.inputFeature, Capabilities.agentStatsFeature,
                                                 Capabilities.cursorFeature, Capabilities.clipboardFeature]))
        let request: StartVideo
        if var last = lastVideoRequest {
            // Reconnecting: the same request, under today's ceiling.
            last.maxBitrate = Self.maxBitrate(for: network)
            request = last
        } else {
            // The Mac's native size isn't known yet: ask for the view's pixels (the session is full screen), long
            // side first. Once the first `videoConfig` says what the display is, the box becomes the picture (§6).
            if !viewport.viewSize.isUsable {
                viewportController.setSizes(video: viewport.videoSize, view: Self.screenBounds)
            }
            let (maxWidth, maxHeight) = VideoSizePolicy.box(
                viewSize: viewport.viewSize, screenScale: screenScale, zoom: 1, native: nil)
            // An agent from before M4 ignores `codec` and sends H.264; the sink follows whatever arrives.
            // The pointer is drawn here (§5): an agent that can't leave it out of the picture says so in
            // `VideoConfig.cursor`, and an M3 agent ignores the field.
            request = StartVideo(codec: fellBackToH264 ? VideoCodec.h264.rawValue : codecs[0], maxWidth: maxWidth,
                                 maxHeight: maxHeight, fps: fps, cursor: StartVideo.cursorLocal,
                                 maxBitrate: Self.maxBitrate(for: network))
        }
        lastVideoRequest = request
        var configuration = ClientSession.Configuration(hello: hello, video: request)
        // Nothing travels at connect (Q2): the policy only lets the Mac send what is copied from now on.
        configuration.clipboardPolicy = clipboard.policy(for: network)
        let session = ClientSession(
            transport: QUICTransport(tls: .client(identity: identity, pinning: host.fingerprint)),
            endpoints: host.endpoints,
            configuration: configuration,
            clipboard: clipboard.pasteboard)
        self.session = session
        clipboard.sendInput = { [weak self] in self?.send($0) }
        clipboard.canControl = { [weak self] in self?.canControl ?? false }
        clipboard.attach(session)
        let network = self.network
        Task { await session.setNetwork(network.kind, constrained: network.constrained) }

        runTask = Task { [weak self] in
            let events = Task { @MainActor [weak self] in
                for await event in session.events {
                    guard let self, self.session === session else { continue }
                    self.handle(event)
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
                    guard let self, self.session === session else { continue }
                    self.noteStats(stats)
                    let sent = session.inputSeq
                    if sent > 0 {
                        let acked = self.cursor?.ackSeq ?? 0
                        self.inputStats = (sent, sent >= acked ? sent - acked : 0)
                    }
                    self.timeline = await session.timeline
                }
            }
            let agentStats = Task { @MainActor [weak self] in
                for await stats in session.agentStats {
                    guard let self, self.session === session else { continue }
                    self.agentStats = stats
                }
            }
            let clipboardEvents = Task { @MainActor [weak self] in
                for await event in session.clipboardEvents {
                    guard let self, self.session === session else { continue }
                    self.clipboard.handle(event)
                }
            }
            let reason = await session.run()
            _ = await (events.value, display.value, stats.value, agentStats.value, clipboardEvents.value)
            guard let self, self.session === session else { return }
            self.session = nil
            self.sessionEnded(reason)
        }
    }

    /// The session is over by itself (not by `disconnect`): reconnect, or say why it ended.
    private func sessionEnded(_ reason: SessionEndReason) {
        switch reason {
        case .notPaired, .agentIdentityMismatch, .peerSaidBye(Bye.revoked): if let host { onNeedsPairing(host.id) }
        default: break
        }
        // Only a session that was streaming is resumed by itself; a first connect that fails says so.
        guard lastStream != nil else { return end(reason) }
        let now = ContinuousClock.now
        let lost = lostAt ?? now
        lostAt = lost
        guard isInForeground else {
            // Lost in the background: try again on return, if asking again can help at all.
            var probe = reconnectPolicy
            endBackgroundTask()
            if case .retry = probe.next(after: reason, elapsed: .zero) {
                resumeOnForeground = true
                pausedInBackground = false
                badge = "Reconnecting…"
            } else {
                end(reason)
            }
            return
        }
        switch reconnectPolicy.next(after: reason, elapsed: now - lost) {
        case .giveUp:
            log.notice("reconnect: giving up after \(String(describing: reason), privacy: .public)")
            end(reason)
        case .retry(let delay):
            log.notice("reconnect: \(String(describing: reason), privacy: .public), again in \(delay, privacy: .public)")
            badge = "Reconnecting…"
            reconnectTask = Task { [weak self] in
                do { try await Task.sleep(for: delay) } catch { return }
                guard let self, self.isInForeground else { return }
                self.startSession()
            }
        }
    }

    private func end(_ reason: SessionEndReason) {
        badge = nil
        lostAt = nil
        endBackgroundTask()
        phase = .ended(Self.describe(reason))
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
        #if DEBUG
        if isDemo { return noteDemoInput(event) }
        #endif
        guard let session else { return }
        session.sendInput(event)
        inputEventsSent += 1
    }

    /// The size of the rectangle the picture is aspect-fitted into (M5-DESIGN §3.3: `ScreenPlacement`'s content
    /// rectangle), and the display scale of the screen it is on. The video box follows 400 ms after they settle.
    func setViewSize(_ size: CGSize, scale: CGFloat) {
        let scaleChanged = scale > 0 && scale.isFinite && scale != viewScale
        if scaleChanged { viewScale = scale }
        guard size.isUsable, size != viewport.viewSize || scaleChanged else { return }
        if size != viewport.viewSize { viewportController.setSizes(video: viewport.videoSize, view: size) }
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
        // An agent from before M4 ignores the ceiling: don't restart its stream for it.
        if agentFeatures.contains(Capabilities.stopVideoFeature) { request.maxBitrate = Self.maxBitrate(for: network) }
        guard viewport.viewSize.isUsable else { return request }
        // More pixels when zoomed in (§6 item 3), only from an agent that says how many it has; on cellular no
        // more than the 1.5 step (§13 R7).
        var zoom: CGFloat = native == nil ? 1 : viewport.zoom
        if network.kind == NetworkKind.cellular { zoom = min(zoom, 1.5) }
        let box = VideoSizePolicy.box(viewSize: viewport.viewSize, screenScale: screenScale, zoom: zoom, native: native)
        request.maxWidth = box.maxWidth
        request.maxHeight = box.maxHeight
        return request
    }

    private func updateVideoRequest() {
        guard session != nil || isDemoSession, let last = lastVideoRequest, case .streaming(_, let config) = phase
        else { return }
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
        // The demo session only logs the box.
        if let session { Task { await session.requestVideo(desired) } }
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
        #if DEBUG
        endDemo()
        #endif
        videoUpdateTask?.cancel()
        followTicker.isRunning = false
        reconnectTask?.cancel()
        reconnectTask = nil
        networkTask?.cancel()
        networkTask = nil
        badge = nil
        lostAt = nil
        resumeOnForeground = false
        pausedInBackground = false
        endBackgroundTask()
        dropSession()
        clipboard.reset()
        phase = .idle
    }

    /// Ends the current session without reporting it: its end handler sees it is no longer current.
    private func dropSession() {
        guard let session else { return }
        session.sendInput(.releaseAll)
        self.session = nil
        runTask = nil
        Task { await session.stop() }
    }

    /// To the background: against an agent that can stop video, keep the connection (up to 20 s, inside a
    /// background task) and stop the stream; otherwise disconnect, as M3 does, and reconnect on return.
    func didEnterBackground() {
        isInForeground = false
        reconnectTask?.cancel()
        reconnectTask = nil
        if badge != nil, session == nil {
            // Was waiting to reconnect: do it on return.
            resumeOnForeground = true
            return
        }
        guard let session, isActive else { return }
        session.sendInput(.releaseAll)
        if case .streaming = phase, agentFeatures.contains(Capabilities.stopVideoFeature) {
            pausedInBackground = true
            backgroundTask = UIApplication.shared.beginBackgroundTask(withName: "Keep the Mac connected") { [weak self] in
                // iOS wants the time back: let the connection go now.
                MainActor.assumeIsolated { self?.backgroundHoldEnded() }
            }
            backgroundTimer = Task { [weak self] in
                do { try await Task.sleep(for: Self.backgroundHold) } catch { return }
                self?.backgroundHoldEnded()
            }
            badge = "Resuming…"
            Task { await session.stopVideo() }
        } else {
            resumeOnForeground = true
            dropSession()
            if lastStream != nil { badge = "Reconnecting…" } else { phase = .idle }
        }
    }

    /// The background hold is over (20 s, or iOS asked): close the connection and reconnect on return.
    private func backgroundHoldEnded() {
        guard !isInForeground else { return endBackgroundTask() }
        if pausedInBackground {
            pausedInBackground = false
            resumeOnForeground = true
            badge = "Reconnecting…"
            dropSession()
        }
        endBackgroundTask()
    }

    private func endBackgroundTask() {
        backgroundTimer?.cancel()
        backgroundTimer = nil
        guard backgroundTask != .invalid else { return }
        UIApplication.shared.endBackgroundTask(backgroundTask)
        backgroundTask = .invalid
    }

    func didBecomeActive() {
        isInForeground = true
        endBackgroundTask()
        defer { clipboard.becameActive() }
        if pausedInBackground, let session, let last = lastVideoRequest {
            // Still connected with video stopped: one round trip to a picture.
            pausedInBackground = false
            let request = desiredVideoRequest(from: last, config: lastStream?.config)
            lastVideoRequest = request
            sink.flush()
            Task { await session.requestVideo(request) }
            return
        }
        guard resumeOnForeground else { return }
        resumeOnForeground = false
        if lastStream != nil {
            // The reconnect window starts now, not when the connection died in the background.
            reconnectPolicy = ReconnectPolicy()
            lostAt = .now
            badge = "Reconnecting…"
        }
        startSession()
    }

    /// Connects again to the last host, from scratch (the Reconnect button).
    func reconnect() {
        guard let host, let identity else { return }
        connect(to: host, identity: identity, fps: fps)
    }

    // MARK: Pinch-zoom (M4-DESIGN §7)

    /// The touch interpreters' configuration: the user's, with pinch on.
    var inputConfiguration: TrackpadConfiguration {
        var configuration = trackpadConfiguration
        configuration.pinchEnabled = true
        return configuration
    }

    /// What a pinch zooms about.
    enum PinchAnchor {
        /// The Mac's pointer (what is being looked at), or the picture's centre before the pointer is known.
        /// For trackpads, whose touch points are not on the picture: the screen's in trackpad mode, and the deck's.
        case pointer
        /// The fingers, panning with them: direct touch, whose points are the picture's.
        case fingers
    }

    /// A pinch from a touch view.
    func pinch(_ output: TrackpadOutput, anchor: PinchAnchor) {
        switch output {
        case .pinch(let scale, let fingers, let translation):
            var controller = viewportController
            switch anchor {
            case .pointer:
                let centre = CGPoint(x: viewport.viewSize.width / 2, y: viewport.viewSize.height / 2)
                controller.pinch(scale: scale, anchor: pointerViewPoint ?? centre, translation: .zero)
            case .fingers:
                controller.pinch(scale: scale, anchor: fingers, translation: translation)
            }
            setViewport(controller)
        case .pinchEnded:
            var controller = viewportController
            controller.endGesture()
            setViewport(controller)
            updateFollowing()
            // The stream follows the zoom step once the fingers are off (§6 item 3).
            scheduleVideoUpdate()
        case .input, .haptic:
            break
        }
    }

    /// Back to the whole picture (the Fit button).
    func fitToView() {
        var controller = viewportController
        controller.reset()
        setViewport(controller)
        updateFollowing()
        scheduleVideoUpdate()
    }

    /// Assigns only a real change, so a frame that changes nothing doesn't redraw the screen.
    private func setViewport(_ controller: ViewportController) {
        if controller != viewportController { viewportController = controller }
    }

    /// Where the Mac's pointer is in view points, predicted; `nil` before the first report.
    var pointerViewPoint: CGPoint? {
        guard let cursor = currentCursor else { return nil }
        let rect = viewport.pictureRect
        guard rect.width > 0 else { return nil }
        return CGPoint(x: rect.minX + CGFloat(cursor.x) * rect.width, y: rect.minY + CGFloat(cursor.y) * rect.height)
    }

    /// The input deck shows a trackpad (M5-DESIGN §3.3): the pointer moves on its own whatever the input mode.
    @ObservationIgnored private var deckHasTrackpad = false

    func setDeckHasTrackpad(_ hasTrackpad: Bool) {
        guard hasTrackpad != deckHasTrackpad else { return }
        deckHasTrackpad = hasTrackpad
        updateFollowing()
    }

    /// Follow the pointer only where it moves on its own: trackpad mode or a trackpad in the deck, zoomed in,
    /// streaming.
    private func updateFollowing() {
        var streaming = false
        if case .streaming = phase { streaming = true }
        followTicker.isRunning = streaming && (inputMode == .trackpad || deckHasTrackpad) && isZoomed
    }

    private func followCursor() {
        guard let cursor = currentCursor, cursor.visible else { return }
        var controller = viewportController
        controller.follow(x: cursor.x, y: cursor.y)
        setViewport(controller)
    }

    // MARK: Local cursor (M4-DESIGN §5)

    /// The pointer to draw this frame: only while the stream leaves it out, it is on the streamed display, and
    /// its position is known. Read once per display frame by `CursorLayerView`.
    var pointerDrawing: PointerDrawing? {
        guard isCursorLocal, let cursor = currentCursor, cursor.visible, case .streaming(_, let config) = phase
        else { return nil }
        let rect = viewport.pictureRect
        guard rect.width > 0 else { return nil }
        // Without the display's point size, take the picture's pixels as 2× points (every Retina Mac).
        let points = CGFloat(config.displayWidthPoints ?? max(config.width / 2, 1))
        return PointerDrawing(
            cursor: cursor, shape: cursor.shapeID == 0 ? nil : session?.cursorShape(cursor.shapeID),
            pictureRect: rect, pictureScale: rect.width / points)
    }

    /// The pointer's predicted position: the session's, or the demo session's own.
    private var currentCursor: ClientSession.CursorState? {
        #if DEBUG
        if isDemo { return demoCursor }
        #endif
        return session?.cursor
    }

    /// The stream leaves the pointer out, so it is drawn here.
    private var isCursorLocal: Bool {
        #if DEBUG
        if isDemo { return true }
        #endif
        return session?.isCursorLocal ?? false
    }

    /// The live stream, or the last one while reconnecting or resuming.
    var shownStream: ShownStream? {
        if case .streaming(let agentName, let config) = phase { return ShownStream(agentName: agentName, config: config) }
        return badge != nil ? lastStream : nil
    }


    // MARK: Demo session (DEBUG, M5-DESIGN §4)

    private var isDemoSession: Bool {
        #if DEBUG
        isDemo
        #else
        false
        #endif
    }

    #if DEBUG
    /// Launched with `-rd.demoSession YES`: the session screen opens on a still picture, so the layout can be
    /// checked in the simulator without a Mac.
    static var launchesDemoSession: Bool { UserDefaults.standard.bool(forKey: "rd.demoSession") }

    /// Streaming with no connection: a still 3024 × 1964 test picture, input accepted and counted, not sent.
    @ObservationIgnored private(set) var isDemo = false
    @ObservationIgnored private var demoCursor: ClientSession.CursorState?
    @ObservationIgnored private var demoStatsTask: Task<Void, Never>?

    func startDemo() {
        disconnect()
        isDemo = true
        let config = VideoConfig(codec: VideoCodec.hevc.rawValue, width: 3024, height: 1964, fps: 60, bitrate: 0,
                                 displayID: 1, displayWidthPoints: 1512, displayHeightPoints: 982,
                                 nativeWidth: 3024, nativeHeight: 1964, cursor: StartVideo.cursorLocal)
        lastVideoRequest = StartVideo(codec: config.codec, maxWidth: 3840, maxHeight: 2160, fps: 60,
                                      cursor: StartVideo.cursorLocal)
        inputStatus = InputStatus(enabled: true)
        demoCursor = ClientSession.CursorState(x: 0.5, y: 0.5, visible: true, shapeID: 0)
        inputEventsSent = 0
        inputStats = (0, 0)
        viewportController.reset()
        viewportController.setSizes(video: CGSize(width: config.width, height: config.height),
                                    view: viewport.viewSize)
        sink.flush(removingImage: true)
        displayLayer.contents = Self.demoPicture(width: config.width, height: config.height)
        lastStream = ShownStream(agentName: "Demo Mac", config: config)
        phase = .streaming(agentName: "Demo Mac", config)
        clipboard.startDemo()
        updateFollowing()
        demoStatsTask = Task { [weak self] in
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(1)) } catch { return }
                guard let self else { return }
                let sent = UInt32(clamping: self.inputEventsSent)
                if self.inputStats?.sent != sent { self.inputStats = (sent, 0) }
            }
        }
        log.notice("demo session started")
    }

    private func endDemo() {
        guard isDemo else { return }
        isDemo = false
        demoStatsTask?.cancel()
        demoStatsTask = nil
        demoCursor = nil
        inputStatus = nil
        lastStream = nil
        displayLayer.contents = nil
    }

    /// Counts the event and moves the demo pointer as the Mac would; keys and buttons go to the log.
    private func noteDemoInput(_ event: InputEvent) {
        inputEventsSent += 1
        guard case .streaming(_, let config) = phase, var cursor = demoCursor else { return }
        switch event {
        case .moveRelative(let dx, let dy):
            let width = Double(config.displayWidthPoints ?? config.width / 2)
            let height = Double(config.displayHeightPoints ?? config.height / 2)
            cursor.x = min(max(cursor.x + Double(dx) / width, 0), 1)
            cursor.y = min(max(cursor.y + Double(dy) / height, 0), 1)
            demoCursor = cursor
        case .moveAbsolute(_, let x, let y):
            cursor.x = Double(x) / 65535
            cursor.y = Double(y) / 65535
            demoCursor = cursor
        case .key, .button, .text, .releaseAll:
            log.notice("demo input \(String(describing: event), privacy: .public)")
        case .scroll:
            break
        }
    }

    /// A test picture the size of the Mac's display: a grid, the menu-bar strip, and marked corners and centre.
    private static func demoPicture(width: Int, height: Int) -> CGImage? {
        let size = CGSize(width: width, height: height)
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = true
        let image = UIGraphicsImageRenderer(size: size, format: format).image { context in
            let cg = context.cgContext
            let colors = [UIColor.systemIndigo.cgColor, UIColor.systemTeal.cgColor] as CFArray
            if let gradient = CGGradient(colorsSpace: CGColorSpaceCreateDeviceRGB(), colors: colors, locations: [0, 1]) {
                cg.drawLinearGradient(gradient, start: .zero, end: CGPoint(x: size.width, y: size.height), options: [])
            }
            UIColor.white.withAlphaComponent(0.25).setStroke()
            let grid = UIBezierPath()
            for x in stride(from: 0, through: size.width, by: 108) {
                grid.move(to: CGPoint(x: x, y: 0))
                grid.addLine(to: CGPoint(x: x, y: size.height))
            }
            for y in stride(from: 0, through: size.height, by: 108) {
                grid.move(to: CGPoint(x: 0, y: y))
                grid.addLine(to: CGPoint(x: size.width, y: y))
            }
            grid.lineWidth = 2
            grid.stroke()
            // The menu bar, as tall as a notched MacBook's (37 pt at 2×).
            UIColor.black.withAlphaComponent(0.6).setFill()
            UIRectFill(CGRect(x: 0, y: 0, width: size.width, height: 74))
            let attributes: [NSAttributedString.Key: Any] = [
                .font: UIFont.systemFont(ofSize: 40, weight: .semibold), .foregroundColor: UIColor.white,
            ]
            NSString(string: "  Demo Mac    File    Edit    View    Window    Help").draw(
                at: CGPoint(x: 24, y: 12), withAttributes: attributes)
            let title: [NSAttributedString.Key: Any] = [
                .font: UIFont.systemFont(ofSize: 160, weight: .bold), .foregroundColor: UIColor.white,
            ]
            let text = NSString(string: "\(width) × \(height)")
            let textSize = text.size(withAttributes: title)
            text.draw(at: CGPoint(x: (size.width - textSize.width) / 2, y: (size.height - textSize.height) / 2),
                      withAttributes: title)
            UIColor.systemOrange.setFill()
            let mark: CGFloat = 120
            for corner in [CGPoint(x: 0, y: 74), CGPoint(x: size.width - mark, y: 74),
                           CGPoint(x: 0, y: size.height - mark), CGPoint(x: size.width - mark, y: size.height - mark)] {
                UIRectFill(CGRect(origin: corner, size: CGSize(width: mark, height: mark)))
            }
        }
        return image.cgImage
    }
    #endif

    // MARK: Network

    private func startNetworkMonitor() {
        guard networkTask == nil else { return }
        networkTask = Task { [weak self] in
            for await status in NetworkKind.updates() {
                guard let self else { return }
                self.networkChanged(status)
            }
        }
    }

    private func networkChanged(_ status: NetworkKind.Status) {
        guard status != network else { return }
        log.notice("network \(status.kind ?? "none", privacy: .public)\(status.constrained ? " (Low Data Mode)" : "", privacy: .public)")
        network = status
        if let session { Task { await session.setNetwork(status.kind, constrained: status.constrained) } }
        clipboard.networkChanged(status)
        // The ceiling travels in `StartVideo.maxBitrate` too.
        scheduleVideoUpdate()
    }

    /// The client's bitrate ceiling for `StartVideo.maxBitrate` (§11 Q3): Low Data Mode 1.5 Mbit/s, cellular the
    /// setting (8 by default), otherwise none.
    static func maxBitrate(for network: NetworkKind.Status) -> Int? {
        if network.constrained { return SessionSettings.lowDataModeBitrate }
        if network.kind == NetworkKind.cellular { return SessionSettings.cellularLimit.bitrate }
        return nil
    }

    private func handle(_ event: ClientSession.Event) {
        defer { if case .state = event { updateFollowing() } }
        switch event {
        case .roundTrip(let roundTrip):
            self.roundTrip = roundTrip
        case .state(.connecting):
            phase = .connecting
        case .state(.handshaking):
            phase = .handshaking
        case .state(.ready(let ack)), .state(.startingVideo(let ack)):
            if case .handshaking = phase, let host { onConnected(host.id) }
            agentFeatures = ack.capabilities.features
            phase = .connected(agentName: ack.agentName, version: ack.version)
            if let session {
                Task {
                    self.endpoint = await session.connectedEndpoint ?? self.endpoint
                    self.clipboard.established(session, negotiated: await session.isClipboardNegotiated)
                }
            }
        case .state(.streaming(let ack, let config)):
            phase = .streaming(agentName: ack.agentName, config)
            agentFeatures = ack.capabilities.features
            lastStream = ShownStream(agentName: ack.agentName, config: config)
            if let session, !clipboard.isAvailable {
                Task { self.clipboard.established(session, negotiated: await session.isClipboardNegotiated) }
            }
            videoFailed = nil
            badge = nil
            lostAt = nil
            reconnectPolicy.succeeded()
            // A new epoch keeps the zoom and what is at the centre.
            viewportController.setSizes(video: CGSize(width: config.width, height: config.height), view: viewport.viewSize)
            updateFollowing()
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
            badge = nil
        case .state(.ended):
            break   // `sessionEnded` decides: reconnect, or say why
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

    /// The display scale of the screen the session view is on, from the view (M5-DESIGN §3.3): on the iPhone Duo
    /// `UIScreen.main` can describe the other display.
    @ObservationIgnored private var viewScale: CGFloat?

    /// Device pixels per point (M4 §6: `nativeScale`, which is what the panel really has). The scene's screen
    /// gives it while its scale is the view's; otherwise the view's scale.
    private var screenScale: CGFloat {
        let screen = Self.screen
        guard let viewScale else { return screen?.nativeScale ?? 3 }
        if let screen, screen.scale == viewScale { return screen.nativeScale }
        return viewScale
    }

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
