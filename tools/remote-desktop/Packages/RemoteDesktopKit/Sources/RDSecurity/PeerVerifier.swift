import Foundation

/// Decides whether to trust the certificate chain a peer presented in the TLS handshake.
///
/// There is no public CA anywhere in this system. M1 accepts any peer; M3 pins the fingerprints
/// exchanged during pairing by supplying a different verifier. Nothing else changes.
public protocol PeerVerifier: Sendable {
    /// - Parameter certificateChain: DER-encoded certificates, leaf first.
    func verify(certificateChain: [Data]) async -> Bool
}

/// Trusts every peer. **M1 only**: with this verifier the connection is encrypted but not
/// authenticated, so anyone who can reach the port can connect. The name is meant to look wrong.
public struct InsecureAcceptAnyPeer: PeerVerifier {
    public init() {}

    public func verify(certificateChain: [Data]) async -> Bool { true }
}

/// The TLS settings for one side of a connection.
public struct TLSConfiguration: Sendable {
    /// Required to listen. For a client it is `nil` in M1 and set in M3 (mutual authentication).
    public var identity: TLSIdentity?
    /// Called with the peer's certificate chain. On a listener it only runs when
    /// `requireClientCertificate` is true.
    public var verifier: any PeerVerifier
    /// Listener only: demand a client certificate. False in M1, true from M3.
    public var requireClientCertificate: Bool

    public init(
        identity: TLSIdentity? = nil, verifier: any PeerVerifier, requireClientCertificate: Bool = false
    ) {
        self.identity = identity
        self.verifier = verifier
        self.requireClientCertificate = requireClientCertificate
    }

    /// M1's configuration: present `identity` if there is one, and trust any peer.
    public static func insecure(identity: TLSIdentity? = nil) -> TLSConfiguration {
        TLSConfiguration(identity: identity, verifier: InsecureAcceptAnyPeer())
    }
}
