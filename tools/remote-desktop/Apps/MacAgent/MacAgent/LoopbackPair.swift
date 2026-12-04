#if DEBUG
import Foundation
import RDProtocol
import RDSecurity
import RDSession
import RDTransport

/// Debug only (M3 step 19): an agent and a client that trust only each other, for the self-tests and the
/// loopback viewer. Both identities are ephemeral (in memory, never in the Keychain) and each side pins the
/// other's certificate, so these tools exercise real mutual TLS without touching the paired-device list or the
/// Tailscale-only listener.
struct LoopbackPair: Sendable {
    let agentTLS: TLSConfiguration
    let clientTLS: TLSConfiguration

    init() throws {
        let agent = try EphemeralIdentityStore().loadOrCreate(commonName: "rd-loopback-agent")
        let client = try EphemeralIdentityStore().loadOrCreate(commonName: "rd-loopback-client")
        agentTLS = TLSConfiguration(identity: agent.tls,
                                    verifier: PinnedPeerVerifier(fingerprints: [client.fingerprint]),
                                    requireClientCertificate: true)
        clientTLS = .client(identity: client.tls, pinning: agent.fingerprint)
    }

    /// Port for the loopback viewer's own agent; the real agent uses 7300 on Tailscale, the input self-test 7301.
    static let viewerPort: UInt16 = 7302
    /// Port for the clipboard self-test's agent (M7).
    static let clipboardTestPort: UInt16 = 7303

    /// A screen-streaming agent on 127.0.0.1 that serves one viewer at a time until cancelled, configured
    /// as the real agent (adaptive rate control, HEVC). `link` simulates a slower network (M4-DESIGN §4.4);
    /// `onStats` gets the session's `AgentStats`. `clipboard` is shared with the viewer (M7).
    func runScreenAgent(port: UInt16 = viewerPort, name: String, link: ThrottledTransport.Link = .unlimited,
                        warmWindow: Duration = .zero, clipboard: (any LocalClipboard)? = nil,
                        onStats: @escaping @Sendable (AgentStats) -> Void = { _ in }) async throws {
        let transport = ThrottledTransport(QUICTransport(tls: agentTLS), link: link)
        let listener = try await transport.listen(on: .loopback(port: port))
        do {
            try await serve(listener, name: name, source: ScreenVideoSource(warmWindow: warmWindow), clipboard: clipboard,
                            onStats: onStats)
        } catch {
            await listener.stop()
            throw error
        }
        await listener.stop()
    }

    private func serve(_ listener: any TransportListener, name: String, source: ScreenVideoSource,
                       clipboard: (any LocalClipboard)?, onStats: @escaping @Sendable (AgentStats) -> Void) async throws {
        for try await connection in listener.connections {
            var configuration = AgentController.sessionConfiguration()
            configuration.agentName = name
            let session = AgentSession(connection: connection, configuration: configuration,
                                       source: source, inputSink: nil, clipboard: clipboard)
            let stats = Task {
                for await stats in session.agentStats { onStats(stats) }
            }
            _ = await session.run()
            stats.cancel()
            if Task.isCancelled { await source.shutdown() }
            if Task.isCancelled { break }
        }
    }
}
#endif
