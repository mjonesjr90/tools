import Foundation

/// A Mac this phone has paired with (docs/M3-DESIGN.md §6). Nothing in it is secret: the
/// fingerprint is the pin, and the phone's key stays in the Keychain.
public struct PairedHost: Sendable, Codable, Equatable, Identifiable {
    /// The agent's own ID from `pairResult`. Pairing again with the same Mac yields the same ID,
    /// so the app replaces the old entry.
    public var id: String
    public var name: String
    /// Where to reach the agent, tried in order: its Tailscale IPv4 address, then its MagicDNS name.
    public var addresses: [String]
    public var port: UInt16
    /// SHA-256 of the agent's certificate. The only certificate this host entry trusts.
    public var fingerprint: CertificateFingerprint
    public var pairedAt: Date
    public var lastConnectedAt: Date?
    /// Set after a session ended with `.notPaired` or `.agentIdentityMismatch`: this entry no
    /// longer works and the UI offers to pair again.
    public var needsPairing: Bool

    public init(
        id: String, name: String, addresses: [String], port: UInt16 = 7300, fingerprint: CertificateFingerprint,
        pairedAt: Date, lastConnectedAt: Date? = nil, needsPairing: Bool = false
    ) {
        self.id = id
        self.name = name
        self.addresses = addresses
        self.port = port
        self.fingerprint = fingerprint
        self.pairedAt = pairedAt
        self.lastConnectedAt = lastConnectedAt
        self.needsPairing = needsPairing
    }
}
