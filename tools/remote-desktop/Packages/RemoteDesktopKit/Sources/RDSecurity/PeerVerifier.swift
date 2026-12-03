import Foundation

/// Decides whether to trust the certificate chain a peer presented in the TLS handshake.
///
/// There is no public CA anywhere in this system. Both sides pin the fingerprints exchanged
/// during pairing: the client with `PinnedPeerVerifier`, the agent with `PairingAuthority.verifier`.
public protocol PeerVerifier: Sendable {
    /// - Parameter certificateChain: DER-encoded certificates, leaf first.
    func verify(certificateChain: [Data]) async -> Bool
}

/// Trusts every peer. **Tests only**: with this verifier the connection is encrypted but not
/// authenticated, so anyone who can reach the port can connect. The name is meant to look wrong,
/// and it is only visible with `@_spi(Insecure) import RDSecurity`.
@_spi(Insecure)
public struct InsecureAcceptAnyPeer: PeerVerifier {
    public init() {}

    public func verify(certificateChain: [Data]) async -> Bool { true }
}

/// The TLS settings for one side of a connection.
public struct TLSConfiguration: Sendable {
    /// Required to listen, and for a client that the agent should recognise (mutual authentication).
    public var identity: TLSIdentity?
    /// Called with the peer's certificate chain. On a listener it only runs when
    /// `requireClientCertificate` is true.
    public var verifier: any PeerVerifier
    /// Listener only: demand a client certificate.
    public var requireClientCertificate: Bool

    public init(
        identity: TLSIdentity? = nil, verifier: any PeerVerifier, requireClientCertificate: Bool = false
    ) {
        self.identity = identity
        self.verifier = verifier
        self.requireClientCertificate = requireClientCertificate
    }

    /// M1's configuration: present `identity` if there is one, and trust any peer. Tests only.
    @_spi(Insecure)
    public static func insecure(identity: TLSIdentity? = nil) -> TLSConfiguration {
        TLSConfiguration(identity: identity, verifier: InsecureAcceptAnyPeer())
    }
}

/// Trusts a peer whose leaf certificate has one of the given SHA-256 fingerprints, and nobody else.
/// No CA, no names and no validity dates are involved: the pin is on the exact certificate bytes.
public struct PinnedPeerVerifier: PeerVerifier {
    public let fingerprints: Set<CertificateFingerprint>

    public init(fingerprints: Set<CertificateFingerprint>) {
        self.fingerprints = fingerprints
    }

    public func verify(certificateChain: [Data]) async -> Bool {
        guard let leaf = certificateChain.first else { return false }
        return fingerprints.contains(CertificateFingerprint(sha256OfDER: leaf))
    }
}

extension TLSConfiguration {
    /// Client: present `identity`, trust exactly one agent certificate.
    public static func client(identity: TLSIdentity, pinning fingerprint: CertificateFingerprint) -> TLSConfiguration {
        TLSConfiguration(identity: identity, verifier: PinnedPeerVerifier(fingerprints: [fingerprint]))
    }
}
