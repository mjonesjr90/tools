import Foundation
import RDSecurity
import RDTransport

/// Go/no-go A (docs/M3-DESIGN.md §8.2): proves that this device's identity, wherever its key
/// lives, can sign a TLS 1.3 handshake as a server **and** as a client.
///
/// Runs a QUIC listener and a client in this process on 127.0.0.1, both presenting `identity` and
/// both pinning its certificate, then sends a few bytes each way.
public enum IdentitySelfTest {
    public struct Report: Sendable, Equatable {
        public var protection: KeyProtection
        /// The identity's short fingerprint, for the log.
        public var fingerprint: String
        public var passed: Bool
        /// From `connect` to the agent side holding a verified connection.
        public var handshakeMilliseconds: Double?
        /// What went wrong, when `passed` is false.
        public var failure: String?

        /// One line for a log or a debug row.
        public var summary: String {
            let key = "key: \(protection.rawValue), certificate \(fingerprint)"
            if passed, let handshakeMilliseconds {
                return "PASS (\(key), mutual TLS handshake \(String(format: "%.1f", handshakeMilliseconds)) ms)"
            }
            return "FAIL (\(key)): \(failure ?? "unknown")"
        }
    }

    public static func run(_ identity: DeviceIdentity, timeout: Duration = .seconds(10)) async -> Report {
        var report = Report(
            protection: identity.protection, fingerprint: identity.fingerprint.shortDescription, passed: false)
        do {
            let milliseconds = try await withTimeout(timeout) { try await handshake(identity.tls) }
            report.passed = true
            report.handshakeMilliseconds = milliseconds
        } catch {
            report.failure = String(describing: error)
        }
        return report
    }

    private static func handshake(_ identity: TLSIdentity) async throws -> Double {
        let pin = PinnedPeerVerifier(fingerprints: [identity.certificateFingerprint])
        let agentTLS = TLSConfiguration(identity: identity, verifier: pin, requireClientCertificate: true)
        let listener = try await QUICTransport(tls: agentTLS).listen(on: .loopback(port: 0))
        defer { Task { await listener.stop() } }

        let clock = ContinuousClock()
        let start = clock.now
        let client = try await QUICTransport(tls: .client(identity: identity, pinning: identity.certificateFingerprint))
            .connect(to: Endpoint(host: "127.0.0.1", port: listener.port))
        defer { Task { await client.close(.normal) } }
        // The listener yields a connection only after the agent side has verified the client's certificate.
        var accepted: (any TransportConnection)?
        for try await connection in listener.connections {
            accepted = connection
            break
        }
        guard let server = accepted else { throw TransportError.connectionClosed }
        defer { Task { await server.close(.normal) } }
        let elapsed = clock.now - start

        guard client.peerFingerprint == identity.certificateFingerprint,
            server.peerFingerprint == identity.certificateFingerprint
        else {
            throw TransportError.connectFailed("a side did not see the expected certificate")
        }
        let echo = Task {
            for try await stream in server.inboundStreams {
                try await stream.send(try await stream.readToEnd(limit: 64), endOfStream: true)
                return
            }
        }
        let stream = try await client.openStream(.bidirectional)
        let message = Data("identity self-test".utf8)
        try await stream.send(message, endOfStream: true)
        guard try await stream.readToEnd(limit: 64) == message else {
            throw TransportError.connectFailed("the echo did not match")
        }
        try await echo.value
        return Double(elapsed.components.seconds) * 1000 + Double(elapsed.components.attoseconds) / 1e15
    }
}
