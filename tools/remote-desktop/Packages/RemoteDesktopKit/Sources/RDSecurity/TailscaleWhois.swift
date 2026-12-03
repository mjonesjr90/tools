import Foundation

/// What Tailscale knows about the node behind an address (`tailscale whois`).
public struct TailscalePeer: Sendable, Equatable {
    /// `Node.StableID`.
    public var nodeID: String
    /// `Node.ComputedName`, e.g. `malcoms-iphone`.
    public var nodeName: String
    /// `Node.User`: the numeric ID of the Tailscale user the node belongs to.
    public var userID: Int64
    /// `Node.Tags`. A tagged node belongs to no user.
    public var tags: [String]

    public init(nodeID: String, nodeName: String, userID: Int64, tags: [String] = []) {
        self.nodeID = nodeID
        self.nodeName = nodeName
        self.userID = userID
        self.tags = tags
    }
}

/// This Mac's own Tailscale node (`tailscale status`).
public struct TailscaleSelf: Sendable, Equatable {
    /// `Self.UserID`.
    public var userID: Int64
    /// `Self.TailscaleIPs`, as reported.
    public var addresses: [String]
    /// `Self.DNSName` without the trailing dot: the MagicDNS name.
    public var dnsName: String?
    /// `BackendState == "Running"`.
    public var running: Bool

    public init(userID: Int64, addresses: [String], dnsName: String? = nil, running: Bool = true) {
        self.userID = userID
        self.addresses = addresses
        self.dnsName = dnsName
        self.running = running
    }
}

public enum WhoisResult: Sendable, Equatable {
    case peer(TailscalePeer)
    /// Tailscale answered, and it does not know that address.
    case notFound
    /// The question could not be asked or the answer not read: no CLI, a timeout, unexpected output.
    case unavailable(String)
}

/// Asks the local Tailscale who is behind an address. The agent uses it on every connection
/// (docs/M3-DESIGN.md §5.3); tests use a fake.
public protocol TailscaleWhois: Sendable {
    func whois(address: String) async -> WhoisResult
    /// This Mac's own node, or `nil` if Tailscale cannot be asked.
    func status() async -> TailscaleSelf?
}
