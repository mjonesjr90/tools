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

    /// A screen-streaming agent on 127.0.0.1 that serves one viewer at a time until cancelled.
    func runScreenAgent(port: UInt16 = viewerPort, name: String) async throws {
        let listener = try await QUICTransport(tls: agentTLS).listen(on: .loopback(port: port))
        do {
            try await serve(listener, name: name)
        } catch {
            await listener.stop()
            throw error
        }
        await listener.stop()
    }

    private func serve(_ listener: any TransportListener, name: String) async throws {
        for try await connection in listener.connections {
            let session = AgentSession(
                connection: connection,
                configuration: .init(agentName: name,
                                     capabilities: Capabilities(maxVideoWidth: 3840, maxVideoHeight: 2160)),
                source: ScreenVideoSource(), inputSink: nil)
            _ = await session.run()
            if Task.isCancelled { break }
        }
    }
}
#endif
