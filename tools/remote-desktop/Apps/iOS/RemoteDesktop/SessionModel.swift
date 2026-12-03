import Foundation
import Observation
import RDProtocol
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
        case ended(String)
    }

    private(set) var phase: Phase = .idle
    private(set) var roundTrip: RoundTrip?
    private(set) var endpoint: Endpoint?

    private var session: ClientSession?
    private var runTask: Task<Void, Never>?
    /// Set when the app went to the background mid-session, so it reconnects on return.
    private var resumeOnForeground = false

    var isActive: Bool {
        switch phase {
        case .connecting, .handshaking, .connected: true
        case .idle, .ended: false
        }
    }

    func connect(host: String, port: UInt16, fps: Int) {
        disconnect()
        let endpoint = Endpoint(host: host.trimmingCharacters(in: .whitespaces), port: port)
        self.endpoint = endpoint
        roundTrip = nil
        phase = .connecting

        let device = UIDevice.current
        let hello = Hello(
            deviceName: device.name, deviceModel: device.model,
            appVersion: Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0",
            capabilities: Capabilities(maxVideoWidth: 3840, maxVideoHeight: 2160, maxFps: fps))
        // M1 step 9: control channel only. Video (`StartVideo(…, fps:)`) is requested from step 18.
        let session = ClientSession(
            transport: QUICTransport(tls: .insecure()), endpoint: endpoint,
            configuration: .init(hello: hello, video: nil))
        self.session = session

        runTask = Task { [weak self] in
            let events = Task { @MainActor [weak self] in
                for await event in session.events {
                    self?.handle(event)
                }
            }
            let reason = await session.run()
            await events.value
            guard let self, self.session === session else { return }
            self.phase = .ended(Self.describe(reason))
            self.session = nil
        }
    }

    func disconnect() {
        guard let session else { return }
        self.session = nil
        runTask = nil
        phase = .idle
        Task { await session.stop() }
    }

    func didEnterBackground() {
        resumeOnForeground = isActive
        disconnect()
    }

    func didBecomeActive(host: String, port: UInt16, fps: Int) {
        guard resumeOnForeground else { return }
        resumeOnForeground = false
        connect(host: host, port: port, fps: fps)
    }

    private func handle(_ event: ClientSession.Event) {
        switch event {
        case .roundTrip(let roundTrip):
            self.roundTrip = roundTrip
        case .state(.connecting):
            phase = .connecting
        case .state(.handshaking):
            phase = .handshaking
        case .state(.ready(let ack)), .state(.startingVideo(let ack)), .state(.streaming(let ack, _)):
            phase = .connected(agentName: ack.agentName, version: ack.version)
        case .state(.ended(let reason)):
            phase = .ended(Self.describe(reason))
        case .state(.idle):
            break
        }
    }

    private static func describe(_ reason: SessionEndReason) -> String {
        switch reason {
        case .stopped: "Disconnected"
        case .peerSaidBye(let message): message.isEmpty ? "The Mac ended the session" : "The Mac ended the session: \(message)"
        case .rejected(let reject) where reject.code == .busy: "The Mac already has a viewer"
        case .rejected(let reject): "Refused (\(reject.code.rawValue)) \(reject.message)"
        case .timedOut: "The Mac didn't answer in time"
        case .connectFailed(let message): "Couldn't connect: \(message)"
        case .connectionLost: "Connection lost"
        }
    }
}
