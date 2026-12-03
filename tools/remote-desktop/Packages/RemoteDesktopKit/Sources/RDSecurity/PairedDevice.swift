import Foundation

/// A device the agent lets in: one entry of the Mac's authorization list (docs/M3-DESIGN.md §3.3).
public struct PairedDevice: Sendable, Codable, Equatable, Identifiable {
    public static let maxNameLength = 64

    public var id: CertificateFingerprint { fingerprint }
    /// SHA-256 of the certificate the device presented in TLS when it paired. This is its identity.
    public var fingerprint: CertificateFingerprint
    /// What the device called itself in `pairRequest`, cut to `maxNameLength` characters.
    public var name: String
    public var model: String
    public var pairedAt: Date
    public var lastConnectedAt: Date?
    /// The Tailscale node the device paired from (`Node.StableID`). Informational: a device that
    /// later arrives from another node is logged, not refused.
    public var tailscaleNodeID: String?
    public var tailscaleNodeName: String?

    public init(
        fingerprint: CertificateFingerprint, name: String, model: String, pairedAt: Date, lastConnectedAt: Date? = nil,
        tailscaleNodeID: String? = nil, tailscaleNodeName: String? = nil
    ) {
        self.fingerprint = fingerprint
        self.name = name
        self.model = model
        self.pairedAt = pairedAt
        self.lastConnectedAt = lastConnectedAt
        self.tailscaleNodeID = tailscaleNodeID
        self.tailscaleNodeName = tailscaleNodeName
    }
}
