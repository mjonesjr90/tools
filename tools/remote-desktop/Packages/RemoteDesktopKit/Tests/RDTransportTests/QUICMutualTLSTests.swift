import CryptoKit
import Foundation
import RDProtocol
import RDSecurity
import Security
import Testing
@testable import RDTransport

/// Real QUIC over 127.0.0.1 with both sides presenting a certificate and pinning the other's.
@Suite struct QUICMutualTLSTests {
    struct Parties {
        let agent: TLSIdentity
        let client: TLSIdentity

        init() throws {
            agent = try EphemeralIdentityStore().loadOrCreate(commonName: "rd-agent").tls
            client = try EphemeralIdentityStore().loadOrCreate(commonName: "rd-client").tls
        }

        /// A listener that trusts exactly `trusted`.
        func listen(trusting trusted: Set<CertificateFingerprint>) async throws -> any TransportListener {
            let tls = TLSConfiguration(
                identity: agent, verifier: PinnedPeerVerifier(fingerprints: trusted), requireClientCertificate: true)
            return try await QUICTransport(tls: tls).listen(on: .loopback(port: 0))
        }
    }

    static func shortTimeout() -> QUICOptions {
        var options = QUICOptions()
        options.connectTimeout = .seconds(3)
        return options
    }

    /// What a client that the agent refuses observes: either `connect` throws, or it returns (TLS 1.3
    /// lets the client finish first) and the connection then dies.
    static func outcomeOfRefusedConnect(_ transport: QUICTransport, port: UInt16) async throws -> TransportError {
        let connection: any TransportConnection
        do {
            connection = try await transport.connect(to: Endpoint(host: "127.0.0.1", port: port))
        } catch let error as TransportError {
            return error
        }
        return try await within {
            do {
                for try await _ in connection.inboundStreams {}
                return TransportError.connectFailed("the stream of inbound streams finished without an error")
            } catch let error as TransportError {
                return error
            }
        }
    }

    @Test func mutualPinningConnectsAndEachSideSeesTheOther() async throws {
        let parties = try Parties()
        let listener = try await parties.listen(trusting: [parties.client.certificateFingerprint])
        let client = try await QUICTransport(
            tls: .client(identity: parties.client, pinning: parties.agent.certificateFingerprint)
        ).connect(to: Endpoint(host: "127.0.0.1", port: listener.port))
        let server = try await first(listener.connections)

        #expect(client.peerFingerprint == parties.agent.certificateFingerprint)
        #expect(server.peerFingerprint == parties.client.certificateFingerprint)
        #expect(client.remoteAddress == "127.0.0.1")
        #expect(server.remoteAddress == "127.0.0.1")

        let echo = Task {
            for try await stream in server.inboundStreams {
                try await stream.send(try await stream.readToEnd(limit: 1024), endOfStream: true)
                return
            }
        }
        let stream = try await client.openStream(.bidirectional)
        try await stream.send(Data("pinned both ways".utf8), endOfStream: true)
        #expect(try await within { try await stream.readToEnd(limit: 1024) } == Data("pinned both ways".utf8))
        try await within { try await echo.value }

        await client.close(.normal)
        await server.close(.normal)
        await listener.stop()
    }

    @Test func aWrongAgentPinFailsAsPeerNotTrusted() async throws {
        let parties = try Parties()
        let listener = try await parties.listen(trusting: [parties.client.certificateFingerprint])
        let someoneElse = try EphemeralIdentityStore().loadOrCreate(commonName: "rd-agent").fingerprint
        let transport = QUICTransport(tls: .client(identity: parties.client, pinning: someoneElse), options: Self.shortTimeout())
        await #expect(throws: TransportError.peerNotTrusted) {
            _ = try await transport.connect(to: Endpoint(host: "127.0.0.1", port: listener.port))
        }
        await listener.stop()
    }

    @Test func anUnknownClientCertificateNeverReachesTheAcceptLoop() async throws {
        let parties = try Parties()
        let listener = try await parties.listen(trusting: [])
        let transport = QUICTransport(
            tls: .client(identity: parties.client, pinning: parties.agent.certificateFingerprint), options: Self.shortTimeout())
        let outcome = try await Self.outcomeOfRefusedConnect(transport, port: listener.port)
        // The refusal looks like any other close by the peer (see `TransportError.rejectedByPeer`).
        #expect(outcome == .connectionClosed || outcome == .rejectedByPeer)
        #expect(try await first(listener.refusedHandshakes) == "127.0.0.1")
        await listener.stop()
        var yielded = 0
        for try await _ in listener.connections { yielded += 1 }
        #expect(yielded == 0)
    }

    @Test func aClientWithoutACertificateNeverReachesTheAcceptLoop() async throws {
        let parties = try Parties()
        let listener = try await parties.listen(trusting: [parties.client.certificateFingerprint])
        let tls = TLSConfiguration(verifier: PinnedPeerVerifier(fingerprints: [parties.agent.certificateFingerprint]))
        let outcome = try await Self.outcomeOfRefusedConnect(
            QUICTransport(tls: tls, options: Self.shortTimeout()), port: listener.port)
        #expect(outcome == .connectionClosed || outcome == .rejectedByPeer)
        #expect(try await first(listener.refusedHandshakes) == "127.0.0.1")
        await listener.stop()
        var yielded = 0
        for try await _ in listener.connections { yielded += 1 }
        #expect(yielded == 0)
    }

    /// A key that never leaves the Secure Enclave signs both TLS handshakes. The key is not
    /// permanent, so nothing is written to a Keychain and no entitlement is needed.
    @Test(.enabled(if: SecureEnclave.isAvailable)) func secureEnclaveKeysWorkOnBothSides() async throws {
        func enclaveIdentity(_ commonName: String) throws -> TLSIdentity {
            let attributes: [CFString: Any] = [
                kSecAttrKeyType: kSecAttrKeyTypeECSECPrimeRandom,
                kSecAttrKeySizeInBits: 256,
                kSecAttrTokenID: kSecAttrTokenIDSecureEnclave,
                kSecPrivateKeyAttrs: [kSecAttrIsPermanent: false] as [CFString: Any],
            ]
            var error: Unmanaged<CFError>?
            guard let key = SecKeyCreateRandomKey(attributes as CFDictionary, &error) else {
                throw TransportError.connectFailed("no Secure Enclave key: \(String(describing: error?.takeRetainedValue()))")
            }
            let der = try CertificateFactory.selfSigned(commonName: commonName, key: key)
            return try TLSIdentity.make(certificateDER: der, privateKey: key)
        }
        let agent = try enclaveIdentity("rd-agent")
        let clientIdentity = try enclaveIdentity("rd-client")
        let tls = TLSConfiguration(
            identity: agent, verifier: PinnedPeerVerifier(fingerprints: [clientIdentity.certificateFingerprint]),
            requireClientCertificate: true)
        let listener = try await QUICTransport(tls: tls).listen(on: .loopback(port: 0))
        let client = try await QUICTransport(tls: .client(identity: clientIdentity, pinning: agent.certificateFingerprint))
            .connect(to: Endpoint(host: "127.0.0.1", port: listener.port))
        let server = try await first(listener.connections)
        #expect(server.peerFingerprint == clientIdentity.certificateFingerprint)
        #expect(client.peerFingerprint == agent.certificateFingerprint)
        await client.close(.normal)
        await server.close(.normal)
        await listener.stop()
    }
}
