import Carbon.HIToolbox
import CoreGraphics
import AppKit
import Foundation
import OSLog
import RDProtocol
@_spi(Insecure) import RDSecurity
import RDSession
import RDTransport

/// Owns the QUIC listener and the single viewer session (M1-DESIGN §5.2).
actor AgentController {
    private let log = Logger(subsystem: "com.malcomjones.remotedesktop.agent", category: "session")
    private let model: AgentModel
    private var supervisor: ListenerSupervisor?
    private var acceptTask: Task<Void, Never>?
    private var supervisorStateTask: Task<Void, Never>?
    private var session: AgentSession?
    private var statusTask: Task<Void, Never>?
    /// One for the app's lifetime (M2-DESIGN §3.2). Starts disabled; `refreshInputStatus` keeps its status current.
    private let inputSink = CGEventSink()

    init(model: AgentModel) {
        self.model = model
    }

    func setListening(_ on: Bool) async {
        if on { await start() } else { await stop() }
    }

    private func start() async {
        guard supervisor == nil else { return }
        await update { $0.listening = .starting }
        // Ask up front so the agent appears in System Settings › Screen Recording.
        await MainActor.run {
            if !ScreenRecordingPermission.isGranted { ScreenRecordingPermission.request() }
        }
        do {
            let p12 = try await DevIdentityStore().loadOrCreate()
            let identity = try TLSIdentity.importPKCS12(p12, passphrase: DevIdentityStore.passphrase)
            let transport = QUICTransport(tls: .insecure(identity: identity))
            // Tailscale addresses only (M3-DESIGN §5): the supervisor binds each one and follows Tailscale
            // going down, coming back and changing address.
            let supervisor = ListenerSupervisor(transport: transport,
                                                addresses: { LocalInterfaces.tailscale().map(\.address) })
            self.supervisor = supervisor
            let fingerprint = identity.certificateFingerprint.hex
            await update { $0.fingerprint = fingerprint }
            supervisorStateTask = Task {
                for await state in supervisor.states {
                    await self.apply(state)
                }
            }
            acceptTask = Task {
                for await connection in supervisor.connections {
                    // Each session runs on its own so a second viewer gets a `busy` refusal instead of waiting.
                    Task { await self.serve(connection) }
                }
            }
            await supervisor.start()
            statusTask = Task {
                while !Task.isCancelled {
                    await self.refreshInputStatus()
                    try? await Task.sleep(for: .seconds(1))
                }
            }
        } catch {
            await update { $0.listening = .failed(String(describing: error)) }
        }
    }

    private func stop() async {
        acceptTask?.cancel()
        acceptTask = nil
        statusTask?.cancel()
        statusTask = nil
        await supervisor?.stop()
        supervisor = nil
        supervisorStateTask?.cancel()
        supervisorStateTask = nil
        await session?.stop(reason: "listening turned off")
        session = nil
        await update {
            $0.listening = .off
            $0.viewer = nil
        }
    }

    private func apply(_ state: ListenerSupervisor.State) async {
        await update {
            switch state {
            case .stopped: $0.listening = .off
            case .waitingForTailscale: $0.listening = .waitingForTailscale
            case .listening(let addresses, let port): $0.listening = .on(addresses: addresses, port: port)
            case .failed(let message): $0.listening = .failed(message)
            }
        }
    }

    private func serve(_ connection: any TransportConnection) async {
        let busy = session != nil
        let session = AgentSession(
            connection: connection,
            configuration: .init(
                agentName: Host.current().localizedName ?? "Mac",
                capabilities: Capabilities(maxVideoWidth: 3840, maxVideoHeight: 2160)),
            source: busy ? nil : ScreenVideoSource(),
            inputSink: busy ? nil : inputSink,
            isBusy: { busy })
        if !busy { self.session = session }

        let events = Task {
            for await event in session.events {
                await self.handle(event, busy: busy)
            }
        }
        _ = await session.run()
        await events.value
        if !busy, self.session === session {
            self.session = nil
            await update {
                $0.viewer = nil
                $0.stats = nil
            }
        }
    }

    private func handle(_ event: AgentSession.Event, busy: Bool) async {
        log.notice("event busy=\(busy, privacy: .public): \(String(describing: event), privacy: .public)")
        #if DEBUG
        if LoopbackSelfTest.isRequested { SelfTestLog().write("agent \(event)") }
        #endif
        switch event {
        case .established(let hello, let version) where !busy:
            await update {
                $0.viewer = "\(hello.deviceName) (\(hello.deviceModel))"
                $0.lastEvent = "Viewer connected, protocol v\(version)"
            }
        case .videoStarted(let config) where !busy:
            await update { $0.lastEvent = "Streaming \(config.width)×\(config.height) at \(config.fps) fps" }
        case .videoFailed(let message) where !busy:
            await update { $0.lastEvent = "Video failed: \(message)" }
        case .ended(let reason) where !busy:
            let applied = session?.inputEventsApplied ?? 0
            await update { $0.lastEvent = "Session ended: \(reason) · \(applied) input events" }
        case .stats(let stats) where !busy:
            await update {
                $0.stats = String(format: "%.0f ms latency · %.0f ms RTT · %llu frames", stats.latencyMs, stats.rttMs, stats.framesDisplayed)
            }
        case .ended(let reason):
            await update { $0.lastEvent = busy ? "Refused a second viewer" : "Session ended: \(reason)" }
        default:
            break
        }
    }

    /// Opens (or replaces) a pairing offer. Wired to `PairingAuthority` in M3 step 14.
    func beginPairing() async {
        await MainActor.run { model.pairing = .unavailable("Pairing is not wired up yet (M3 step 14).") }
    }

    func cancelPairing() async {
        await MainActor.run { model.pairing = nil }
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
