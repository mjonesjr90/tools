import Carbon.HIToolbox
import CoreGraphics
import AppKit
import Foundation
import OSLog
import RDMedia
import RDProtocol
import RDSecurity
import RDSession
import RDTransport

/// Owns the identity, the paired-device list, the Tailscale-only listener and the single viewer session
/// (M1-DESIGN §5.2, M3-DESIGN §7.1).
actor AgentController {
    private let log = Logger(subsystem: "com.malcomjones.remotedesktop.agent", category: "session")
    private let model: AgentModel
    /// The parts that need the Keychain; made on first use so a Keychain error shows in the menu.
    private var core: Core?
    private let tailscale = TailscaleCLI()
    private let connectionLog = ConnectionLog(fileURL: AgentController.connectionLogURL)

    private var supervisor: ListenerSupervisor?
    /// Bumped (before any await) by every start and stop. Work begun under an older generation must not start a
    /// session: Listening off and Disconnect All have to win over connections still being admitted.
    private var generation = 0
    private var isStarting = false
    private var listenerTasks: [Task<Void, Never>] = []
    private var statusTask: Task<Void, Never>?

    private var session: AgentSession?
    private var sessionDevice: PairedDevice?
    private var sessionStarted: Date?
    /// One for the app's lifetime (M2-DESIGN §3.2). Starts disabled; `refreshInputStatus` keeps its status current.
    private let inputSink = CGEventSink()
    /// Keeps the display on while a viewer is connected.
    private let displayWake = DisplayWake()
    /// One capture for all sessions, so a reconnect within 20 s finds it warm (M4 step 10).
    private let screenSource = ScreenVideoSource()
    private var wakeRelease: Task<Void, Never>?
    private let cursorShapes = SystemCursorShapeSource()
    /// Step 8: the last good bitrate per device and path, and each device's last path, in memory only.
    private var goodBitrates: [String: Int] = [:]
    private var lastPaths: [CertificateFingerprint: AgentStats.Path] = [:]
    /// The two halves of the menu's stats line: the agent's view of the link, and the viewer's latency.
    private var linkStats: String?
    private var viewerStats: String?
    private var streamCodec = "h264"
    private let rateLog = RateLog.isRequested ? RateLog() : nil
    /// The general pasteboard (M7). Given to the session of the one viewer that is not refused as busy.
    nonisolated let pasteboard: MacPasteboard
    /// The menu's *Share Clipboard* switch.
    private var clipboardEnabled = ClipboardSettings.share

    private struct Core {
        let identity: DeviceIdentity
        let authority: PairingAuthority
        let admission: AgentAdmission
    }

    static let connectionLogURL = URL.applicationSupportDirectory
        .appending(path: "RemoteDesktopAgent/connections.log")
    private static let pairedService = "com.malcomjones.remotedesktop.agent.paired"
    private static let listeningKey = "rd.listening"
    private static let requireIdentityKey = "rd.requireTailscaleIdentity"

    init(model: AgentModel, pasteboard: MacPasteboard) {
        self.model = model
        self.pasteboard = pasteboard
    }

    // MARK: - Setup

    private func loadCore() async throws -> Core {
        if let core { return core }
        Self.removeM1DevIdentity()
        let dataProtection = KeychainIdentityStore.isDataProtectionKeychainAvailable
        let identity = try AgentIdentity.load()
        let store = KeychainPairedDeviceStore(service: Self.pairedService, dataProtectionKeychain: dataProtection)
        let authority = try PairingAuthority(store: store)
        let admission = AgentAdmission(authority: authority, whois: tailscale, policy: Self.admissionPolicy())
        let core = Core(identity: identity, authority: authority, admission: admission)
        self.core = core

        let fingerprint = identity.fingerprint.shortDescription
        let software = identity.protection == .software
        await update {
            $0.fingerprint = fingerprint
            $0.keyInSoftware = software
        }
        // Single-consumer streams: one reader each for the app's lifetime.
        Task { [weak self] in
            for await devices in authority.changes {
                await self?.update { $0.pairedDevices = devices }
            }
        }
        Task { [weak self] in
            for await offer in authority.offers where offer == nil {
                await self?.pairingOfferClosed()
            }
        }
        return core
    }

    private static func admissionPolicy() -> AdmissionPolicy {
        let strict = UserDefaults.standard.bool(forKey: requireIdentityKey)
        #if DEBUG
        let allowLocal = UserDefaults.standard.bool(forKey: "rd.allowLocalPeers")
        #else
        let allowLocal = false
        #endif
        return AdmissionPolicy(allowLocalPeers: allowLocal, whois: strict ? .required : .enforceWhenAvailable)
    }

    /// M1/M2 kept a throwaway identity in a `.p12`; M3 doesn't use it.
    private static func removeM1DevIdentity() {
        let url = URL.applicationSupportDirectory.appending(path: "RemoteDesktopAgent/dev-identity.p12")
        try? FileManager.default.removeItem(at: url)
    }

    /// At launch (owner decision M3 Q4): the remembered Listening switch, else on once a device is paired.
    func restoreListening() async {
        do {
            let core = try await loadCore()
            let remembered = UserDefaults.standard.object(forKey: Self.listeningKey) as? Bool
            let devices = await core.authority.devices
            if remembered ?? !devices.isEmpty { await start() }
        } catch {
            await update { $0.listening = .failed(Self.describe(error)) }
        }
    }

    // MARK: - Listening

    func setListening(_ on: Bool) async {
        UserDefaults.standard.set(on, forKey: Self.listeningKey)
        if on { await start() } else { await stop(reason: "listening turned off") }
    }

    private func start() async {
        guard supervisor == nil, !isStarting else { return }
        isStarting = true
        defer { isStarting = false }
        generation += 1
        let generation = self.generation
        await update { $0.listening = .starting }
        // Ask up front so the agent appears in System Settings › Screen Recording.
        await MainActor.run {
            if !ScreenRecordingPermission.isGranted { ScreenRecordingPermission.request() }
        }
        let core: Core
        do {
            core = try await loadCore()
        } catch {
            await update { $0.listening = .failed(Self.describe(error)) }
            return
        }
        guard generation == self.generation else { return }   // stopped while starting
        let transport = QUICTransport(tls: .agent(identity: core.identity.tls, authority: core.authority))
        // Tailscale addresses only (M3-DESIGN §5): the supervisor binds each one and follows Tailscale
        // going down, coming back and changing address.
        let supervisor = ListenerSupervisor(transport: transport,
                                            addresses: { LocalInterfaces.tailscale().map(\.address) })
        self.supervisor = supervisor
        let connectionLog = self.connectionLog
        listenerTasks = [
            Task { [weak self] in
                for await state in supervisor.states {
                    await self?.apply(state)
                }
            },
            Task { [weak self] in
                for await connection in supervisor.connections {
                    // Each connection runs on its own so a second viewer gets a `busy` refusal instead of waiting.
                    Task { await self?.admit(connection, core: core, generation: generation) }
                }
            },
            Task {
                for await address in supervisor.refusedHandshakes {
                    await connectionLog.noteRefusedHandshake(address: address)
                }
            },
        ]
        await supervisor.start()
        statusTask = Task { [weak self] in
            while !Task.isCancelled {
                await self?.refreshInputStatus()
                try? await Task.sleep(for: .seconds(1))
            }
        }
    }

    private func stop(reason: String) async {
        generation += 1
        let supervisor = self.supervisor
        self.supervisor = nil
        statusTask?.cancel()
        statusTask = nil
        listenerTasks.forEach { $0.cancel() }
        listenerTasks = []
        await supervisor?.stop()
        await core?.authority.cancelPairing()
        await session?.stop(reason: reason)
        await endCapture()
        await update {
            $0.listening = .off
            $0.pairing = nil
        }
    }

    private func apply(_ state: ListenerSupervisor.State) async {
        switch state {
        case .listening(let addresses, let port): await connectionLog.record(.listening(addresses: addresses, port: port))
        case .waitingForTailscale: await connectionLog.record(.notListening(reason: "no Tailscale address"))
        case .failed(let message): await connectionLog.record(.notListening(reason: message))
        case .stopped: break
        }
        await update {
            switch state {
            case .stopped: $0.listening = .off
            case .waitingForTailscale: $0.listening = .waitingForTailscale
            case .listening(let addresses, let port): $0.listening = .on(addresses: addresses, port: port)
            case .failed(let message): $0.listening = .failed(message)
            }
        }
    }

    // MARK: - Admission

    private func admit(_ connection: any TransportConnection, core: Core, generation: Int) async {
        let admission = await core.admission.admit(connection)
        let whoisDown = await core.admission.identityCheckUnavailable
        await update { if $0.identityCheckUnavailable != whoisDown { $0.identityCheckUnavailable = whoisDown } }
        switch admission {
        case .session(let device, let node):
            await serve(connection, device: device, node: node, authority: core.authority, generation: generation)
        case .pairing(let node):
            let agent = await agentInfo()
            switch await core.admission.pair(connection, agent: agent, node: node) {
            case .success(let device):
                await connectionLog.record(.paired(device: device.name, fingerprint: device.fingerprint.shortDescription,
                                                   node: node?.nodeName))
                await update { $0.pairing = .paired(deviceName: device.name) }
            case .failure(let failure):
                await connectionLog.record(.pairingFailed(reason: failure, address: connection.remoteAddress))
            }
        case .refused(let reason):
            await connectionLog.record(.refused(reason: reason, address: connection.remoteAddress,
                                                fingerprint: connection.peerFingerprint?.shortDescription))
            await connection.close(.unauthorized)
        }
    }

    private func agentInfo() async -> AgentInfo {
        let defaults = UserDefaults.standard
        let id = defaults.string(forKey: "rd.agentID") ?? {
            let id = UUID().uuidString
            defaults.set(id, forKey: "rd.agentID")
            return id
        }()
        let addresses = supervisor.map { _ in LocalInterfaces.tailscale().map(\.address) } ?? []
        let hostName = await tailscale.status()?.dnsName
        return AgentInfo(id: id, name: Self.macName, addresses: addresses, hostName: hostName)
    }

    private static var macName: String { Host.current().localizedName ?? "Mac" }

    // MARK: - Sessions

    private func serve(_ connection: any TransportConnection, device: PairedDevice, node: TailscalePeer?,
                       authority: PairingAuthority, generation: Int) async {
        // Listening went off (or Disconnect All) while this connection was being admitted.
        guard generation == self.generation, supervisor != nil else {
            await connection.close(.unauthorized)
            return
        }
        // Takeover (M4 step 9): the same device reconnecting (its old connection died uncleanly) replaces
        // its old session instead of being refused as busy until the old one times out.
        if let current = session, let currentDevice = sessionDevice, currentDevice.fingerprint == device.fingerprint {
            let seconds = Int(Date.now.timeIntervalSince(sessionStarted ?? .now))
            session = nil   // the old `serve` then skips its cleanup; this one takes over
            sessionDevice = nil
            sessionStarted = nil
            await connectionLog.record(.sessionEnded(device: currentDevice.name, reason: "replaced", seconds: seconds))
            await current.stop(reason: Bye.replaced)
        }
        let busy = session != nil
        let session = AgentSession(
            connection: connection,
            configuration: Self.sessionConfiguration(startBitrate: goodBitrates[Self.rateKey(device, lastPaths[device.fingerprint])]),
            source: busy ? nil : screenSource,
            inputSink: busy ? nil : inputSink,
            cursorShapes: busy ? nil : cursorShapes,
            clipboard: busy ? nil : pasteboard,
            isBusy: { busy })
        if !busy {
            if !clipboardEnabled { await session.setClipboardEnabled(false) }
            self.session = session
            sessionDevice = device
            sessionStarted = .now
            wakeRelease?.cancel()
            wakeRelease = nil
            displayWake.hold()
            // Revoked between admission and here: `revoke` saw no session for it, so stop it now.
            if case .paired = await authority.classify(device.fingerprint) {} else {
                await session.stop(reason: Bye.revoked, code: .unauthorized)
            }
            await authority.noteConnected(device.fingerprint)
            await connectionLog.record(.sessionStarted(device: device.name, address: connection.remoteAddress,
                                                       node: node?.nodeName))
        }

        let events = Task {
            for await event in session.events {
                await self.handle(event, device: device, busy: busy)
            }
        }
        let rates = Task {
            guard !busy else { return }
            for await stats in session.agentStats {
                await self.show(stats)
            }
        }
        let clipboard = Task {
            guard !busy else { return }
            for await event in session.clipboardEvents {
                await self.show(event, device: device.name)
            }
        }
        let paths = Task {
            guard !busy, let address = connection.remoteAddress else { return }
            await self.followPath(of: address, device: device, session: session)
        }
        let reason = await session.run()
        await events.value
        rates.cancel()
        paths.cancel()
        clipboard.cancel()
        if !busy, let rate = await session.videoRate {
            goodBitrates[Self.rateKey(device, lastPaths[device.fingerprint])] = rate.bitrate
        }
        if !busy, self.session === session {
            let seconds = Int(Date.now.timeIntervalSince(sessionStarted ?? .now))
            await connectionLog.record(.sessionEnded(device: device.name, reason: String(describing: reason),
                                                     seconds: seconds))
            self.session = nil
            sessionDevice = nil
            sessionStarted = nil
            // Held through the warm window, so a quick reconnect finds the display on.
            wakeRelease = Task {
                try? await Task.sleep(for: .seconds(20))
                guard !Task.isCancelled else { return }
                self.releaseWakeIfIdle()
            }
            linkStats = nil
            viewerStats = nil
            await update {
                $0.viewer = nil
                $0.connectedSince = nil
                $0.stats = nil
                $0.clipboardBlocked = nil
            }
        }
    }

    private func handle(_ event: AgentSession.Event, device: PairedDevice, busy: Bool) async {
        #if DEBUG
        if LoopbackSelfTest.isRequested { SelfTestLog().write("agent \(event)") }
        #endif
        switch event {
        case .established(_, let version) where !busy:
            // The paired name, not the one the client sends in Hello.
            await update {
                $0.viewer = device.name
                $0.connectedSince = .now
                $0.lastEvent = "Viewer connected, protocol v\(version)"
            }
        case .videoStarted(let config) where !busy:
            streamCodec = config.codec
            await update {
                $0.lastEvent = "Streaming \(config.width)×\(config.height) \(Self.codecName(config.codec)) at \(config.fps) fps"
            }
        case .videoFailed(let message) where !busy:
            await update { $0.lastEvent = "Video failed: \(message)" }
        case .ended(let reason) where !busy:
            await update { $0.lastEvent = "Session ended: \(reason)" }
        case .stats(let stats) where !busy:
            viewerStats = String(format: "%.0f ms latency · %.0f ms RTT", stats.latencyMs, stats.rttMs)
            await publishStats()
        case .ended:
            await update { $0.lastEvent = busy ? "Refused a second viewer" : "Session ended" }
        default:
            break
        }
    }

    private func releaseWakeIfIdle() {
        if session == nil { displayWake.release() }
    }

    /// Revoke, Disconnect All, Listening off: no warm window.
    private func endCapture() async {
        await screenSource.shutdown()
        wakeRelease?.cancel()
        wakeRelease = nil
        if session == nil { displayWake.release() }
    }

    // MARK: - Rate control (M4-DESIGN §4)

    /// Adaptive rate control and the codecs this Mac can encode. `-rd.rateControl fixed` turns rate
    /// control off (the M3 behaviour), for comparing on a device.
    static func sessionConfiguration(startBitrate: Int? = nil) -> AgentSession.Configuration {
        var configuration = AgentSession.Configuration(
            agentName: macName,
            capabilities: Capabilities(videoCodecs: encodableCodecs, maxVideoWidth: 3840, maxVideoHeight: 2160))
        configuration.rateControl = UserDefaults.standard.string(forKey: "rd.rateControl") == "fixed"
            ? .fixed : .adaptive(startBitrate: startBitrate)
        return configuration
    }

    /// Most preferred first (owner decision M4 Q4: HEVC when both sides can).
    static let encodableCodecs: [String] =
        (VideoEncoder.isSupported(.hevc) ? [VideoCodec.hevc.rawValue] : []) + [VideoCodec.h264.rawValue]

    /// Step 8: tells the session whether the viewer comes direct or through a DERP relay (a relay lowers the
    /// ceiling), every 5 s. The first answer can say relay while Tailscale is still finding the direct path.
    private func followPath(of address: String, device: PairedDevice, session: AgentSession) async {
        while !Task.isCancelled {
            if let path = await tailscale.path(of: address) {
                let kind: AgentStats.Path = path.isDirect ? .direct : .relay
                lastPaths[device.fingerprint] = kind
                await session.setPath(kind, relayRegion: path.relayRegion)
            }
            try? await Task.sleep(for: .seconds(5))
        }
    }

    private static func rateKey(_ device: PairedDevice, _ path: AgentStats.Path?) -> String {
        "\(device.fingerprint)|\(path?.rawValue ?? "unknown")"
    }

    private static func codecName(_ codec: String) -> String { codec == "hevc" ? "HEVC" : "H.264" }

    private func show(_ stats: AgentStats) async {
        rateLog?.write(stats)
        var parts = [String(format: "%.1f Mbit/s", Double(stats.sentBitrate) / 1_000_000),
                     "\(Self.codecName(streamCodec)) \(Int(stats.encodedFps.rounded())) fps"]
        if stats.path == .relay { parts.append("relay \(stats.relayRegion ?? "")".trimmingCharacters(in: .whitespaces)) }
        if stats.scale < 1 { parts.append("\(Int(stats.scale * 100))% size") }
        linkStats = parts.joined(separator: " · ")
        await publishStats()
    }

    private func publishStats() async {
        let line = [linkStats, viewerStats].compactMap(\.self).joined(separator: "\n")
        await update { $0.stats = line.isEmpty ? nil : line }
    }

    // MARK: - Clipboard (M7-DESIGN §4.3)

    /// The menu's *Share Clipboard* switch: off, the pasteboard is neither read nor written and the viewer is
    /// told `"off"`. Persisted in `rd.clipboard`.
    func setClipboardEnabled(_ on: Bool) async {
        UserDefaults.standard.set(on, forKey: ClipboardSettings.shareKey)
        clipboardEnabled = on
        await session?.setClipboardEnabled(on)
        if !on { await update { $0.clipboardBlocked = nil } }
    }

    /// The menu's line for what went where. Types and sizes only, never contents.
    private func show(_ event: ClipboardEvent, device: String) async {
        let time = Date.now.formatted(date: .omitted, time: .shortened)
        let line: String?
        switch event {
        case .sent(let summary, let result):
            log.info("clipboard sent \(summary.description, privacy: .public) \(result.rawValue, privacy: .public)")
            switch result {
            case .applied, .unchanged: line = "Clipboard: \(summary) → \(device), \(time)"
            case .superseded: line = nil
            case .tooLarge: line = "Clipboard: \(summary) too large for \(device), \(time)"
            case .refused: line = "Clipboard: \(device) refused \(summary), \(time)"
            default: line = "Clipboard: \(summary) not delivered to \(device), \(time)"
            }
        case .received(let summary):
            log.info("clipboard received \(summary.description, privacy: .public)")
            line = "Clipboard: \(summary) ← \(device), \(time)"
        case .notSent(let skip):
            log.info("clipboard not sent: \(String(describing: skip), privacy: .public)")
            switch skip {
            case .concealed, .transient: line = "Clipboard: private item not sent, \(time)"
            case .files: line = "Clipboard: file copies are not shared yet, \(time)"
            case .remote: line = "Clipboard: Universal Clipboard item not sent, \(time)"
            case .tooLarge: line = "Clipboard: too large to send, \(time)"
            }
        case .requestFailed, .status:
            line = nil
        }
        guard let line else { return }
        await update { $0.clipboardLast = line }
    }

    /// While a viewer is connected: whether macOS lets the agent read the pasteboard (R2).
    private func refreshClipboardStatus() async {
        guard session != nil, clipboardEnabled else { return }
        let status = await pasteboard.status()
        let blocked: String? = switch status.reason {
        case ClipboardStatus.reasonDenied: "Clipboard: macOS is blocking access"
        case ClipboardStatus.reasonAsk: "Clipboard: macOS asks before each read"
        default: nil
        }
        await update { if $0.clipboardBlocked != blocked { $0.clipboardBlocked = blocked } }
    }

    // MARK: - Pairing, revoke, Disconnect All

    /// Opens (or replaces) a pairing offer: the QR code in the pairing window.
    func beginPairing() async {
        do {
            let core = try await loadCore()
            if supervisor == nil {
                UserDefaults.standard.set(true, forKey: Self.listeningKey)
                await start()
                // `ListenerSupervisor.start()` returns before it binds.
                await supervisor?.refresh()
            }
            let state = await supervisor?.state
            guard case .listening(let addresses, let port) = state,
                  let address = addresses.first(where: { !$0.contains(":") }) ?? addresses.first else {
                await update {
                    $0.pairing = .unavailable(state == .waitingForTailscale
                        ? "This Mac has no Tailscale address. Turn on Tailscale, then try again."
                        : "The agent isn't listening. Turn on Listening, then try again.")
                }
                return
            }
            let offer = await core.authority.beginPairing()
            let payload = PairingPayload(address: address, hostName: await tailscale.status()?.dnsName, port: port,
                                         token: offer.token, fingerprint: core.identity.fingerprint,
                                         agentName: Self.macName)
            await connectionLog.record(.pairingOpened)
            let fingerprint = core.identity.fingerprint.shortDescription
            await update { $0.pairing = .offering(text: payload.text, expires: offer.expires, fingerprint: fingerprint) }
        } catch {
            await update { $0.pairing = .unavailable(Self.describe(error)) }
        }
    }

    /// Closes the offer that expires at `expires` (the window's own), or any offer when nil. A window that
    /// closes late must not cancel the offer a newer window just opened.
    func cancelPairing(expires: Date? = nil) async {
        guard let core, let offer = await core.authority.pairingOffer else {
            await update { $0.pairing = nil }
            return
        }
        if let expires, offer.expires != expires { return }
        await core.authority.cancelPairing()
        await connectionLog.record(.pairingClosed(reason: "window closed"))
        await update { $0.pairing = nil }
    }

    /// The authority closed the offer: success, cancel, or too many wrong codes. Success sets `.paired` from the
    /// accept path, which may land a moment later, so wait briefly before calling the code unusable.
    private func pairingOfferClosed() async {
        try? await Task.sleep(for: .milliseconds(500))
        // A newer offer opened meanwhile; this signal was about the old one.
        if await core?.authority.pairingOffer != nil { return }
        await update {
            if case .offering = $0.pairing {
                $0.pairing = .unavailable("This code can no longer be used. Choose Try Again for a new one.")
            }
        }
    }

    func revoke(_ fingerprint: CertificateFingerprint) async {
        guard let core else { return }
        let name = await core.authority.devices.first { $0.fingerprint == fingerprint }?.name ?? "device"
        do {
            try await core.authority.revoke(fingerprint)
            await connectionLog.record(.revoked(device: name))
            if sessionDevice?.fingerprint == fingerprint {
                await session?.stop(reason: Bye.revoked, code: .unauthorized)
                await endCapture()
            }
        } catch {
            await update { $0.lastEvent = "Couldn't revoke \(name): \(Self.describe(error))" }
        }
    }

    /// The panic button (owner decision M3 Q3): ends the session, closes pairing and turns Listening off.
    func disconnectAll() async {
        await connectionLog.record(.disconnectedAll)
        UserDefaults.standard.set(false, forKey: Self.listeningKey)
        await stop(reason: "disconnected by the Mac")
    }

    /// Owner decision M3 Q2: off = admit when `tailscale whois` can't run (warn); on = refuse.
    func setRequireIdentityCheck(_ on: Bool) async {
        UserDefaults.standard.set(on, forKey: Self.requireIdentityKey)
        await core?.admission.setPolicy(Self.admissionPolicy())
    }

    private static func describe(_ error: any Error) -> String {
        if let error = error as? IdentityStoreError { return "Keychain: \(error)" }
        if let error = error as? PairedStoreError { return "Paired devices: \(error)" }
        return String(describing: error)
    }

    /// Re-reads the permission, "Allow control", secure input and lock state (1 Hz while listening, and right
    /// after the menu changes something) and passes changes on to the session (M2-DESIGN §3.6–3.7).
    func refreshInputStatus() async {
        let secureInput = IsSecureEventInputEnabled()
        let locked = Self.isScreenLocked()
        let model = self.model
        let (granted, allowControl, doubleClickMs) = await MainActor.run {
            let granted = AccessibilityPermission.isGranted
            if model.accessibilityGranted != granted { model.accessibilityGranted = granted }
            if model.secureInput != secureInput { model.secureInput = secureInput }
            if model.screenLocked != locked { model.screenLocked = locked }
            let screen = ScreenRecordingPermission.isGranted
            if model.screenRecordingGranted != screen { model.screenRecordingGranted = screen }
            return (granted, model.allowControl, Int(NSEvent.doubleClickInterval * 1000))
        }
        let before = inputSink.status
        inputSink.updateStatus(accessibilityGranted: granted, allowControl: allowControl, secureInput: secureInput,
                               locked: locked, doubleClickMs: doubleClickMs)
        if inputSink.status != before, let session {
            await session.refreshInputStatus()
        }
        await refreshClipboardStatus()
    }

    /// `CGSSessionScreenIsLocked` is undocumented (M2-DESIGN §3.7); absent means unlocked.
    private static func isScreenLocked() -> Bool {
        guard let dict = CGSessionCopyCurrentDictionary() as? [String: Any] else { return false }
        return (dict["CGSSessionScreenIsLocked"] as? Bool) ?? false
    }

    private func update(_ change: @MainActor @Sendable (AgentModel) -> Void) async {
        let model = self.model
        await MainActor.run { change(model) }
    }
}
