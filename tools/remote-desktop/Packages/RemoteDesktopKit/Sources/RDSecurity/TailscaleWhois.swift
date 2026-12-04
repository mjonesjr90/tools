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

/// How this Mac currently reaches a peer (`Peer[…].CurAddr` / `Relay` in `tailscale status`).
public struct TailscalePath: Sendable, Equatable {
    /// A direct UDP path (also one through a peer relay). `false`: through a DERP relay.
    public var isDirect: Bool
    /// The DERP region in use (`"nyc"`), when relayed.
    public var relayRegion: String?

    public init(isDirect: Bool, relayRegion: String? = nil) {
        self.isDirect = isDirect
        self.relayRegion = relayRegion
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

public enum TailscaleJSONError: Error, Equatable {
    /// The output is not JSON, or lacks a field the check depends on. Names the field, never a value.
    case malformed(String)
}

/// Reads the two JSON documents the Tailscale CLI prints. Pure, so it is tested with fixtures.
///
/// Only the fields the identity check needs are read. The login name and display name are in
/// the output and are deliberately never looked at.
public enum TailscaleJSON {
    /// The output of `tailscale whois --json <address>`.
    public static func parseWhois(_ data: Data) throws(TailscaleJSONError) -> TailscalePeer {
        guard let node = try object(data)["Node"] as? [String: Any] else { throw .malformed("Node") }
        guard let nodeID = node["StableID"] as? String, !nodeID.isEmpty else { throw .malformed("Node.StableID") }
        guard let userID = integer(node["User"]) else { throw .malformed("Node.User") }
        let name = (node["ComputedName"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? trimmedDNSName(node["Name"]) ?? nodeID
        return TailscalePeer(nodeID: nodeID, nodeName: name, userID: userID, tags: node["Tags"] as? [String] ?? [])
    }

    /// The output of `tailscale status --json`.
    public static func parseStatus(_ data: Data) throws(TailscaleJSONError) -> TailscaleSelf {
        let root = try object(data)
        guard let own = root["Self"] as? [String: Any] else { throw .malformed("Self") }
        guard let userID = integer(own["UserID"]) else { throw .malformed("Self.UserID") }
        return TailscaleSelf(
            userID: userID, addresses: own["TailscaleIPs"] as? [String] ?? [], dnsName: trimmedDNSName(own["DNSName"]),
            running: root["BackendState"] as? String == "Running")
    }

    /// The path to the peer that has `peerAddress`, from the output of `tailscale status --json`.
    ///
    /// Direct if the peer has a current address (`CurAddr`); otherwise relayed through the DERP
    /// region in `Relay`. An idle peer shows as relayed until traffic has found the direct path,
    /// which is also how its first packets travel.
    /// - Returns: `nil` if no peer has that address, or Tailscale names neither an address nor a relay for it.
    public static func parsePath(_ status: Data, peerAddress: String) throws(TailscaleJSONError) -> TailscalePath? {
        let root = try object(status)
        guard let wanted = addressBytes(peerAddress) else { return nil }
        guard let peers = root["Peer"] as? [String: Any] else { return nil }
        for case let peer as [String: Any] in peers.values {
            let addresses = peer["TailscaleIPs"] as? [String] ?? []
            guard addresses.contains(where: { addressBytes($0) == wanted }) else { continue }
            if let current = peer["CurAddr"] as? String, !current.isEmpty { return TailscalePath(isDirect: true) }
            if let relay = peer["Relay"] as? String, !relay.isEmpty { return TailscalePath(isDirect: false, relayRegion: relay) }
            return nil
        }
        return nil
    }

    /// An IP literal as its bytes, so two spellings of one IPv6 address compare equal.
    private static func addressBytes(_ text: String) -> [UInt8]? {
        guard !text.contains("%"), text.utf8.count <= 45 else { return nil }
        var v4 = in_addr()
        if inet_pton(AF_INET, text, &v4) == 1 { return withUnsafeBytes(of: &v4) { Array($0) } }
        var v6 = in6_addr()
        if inet_pton(AF_INET6, text, &v6) == 1 { return withUnsafeBytes(of: &v6) { Array($0) } }
        return nil
    }

    private static func object(_ data: Data) throws(TailscaleJSONError) -> [String: Any] {
        guard let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
            throw .malformed("not a JSON object")
        }
        return root
    }

    /// A whole number, and not a boolean (which `NSNumber` would also convert).
    private static func integer(_ value: Any?) -> Int64? {
        guard let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID(),
            Double(number.int64Value) == number.doubleValue
        else { return nil }
        return number.int64Value
    }

    /// MagicDNS names come with a trailing dot.
    private static func trimmedDNSName(_ value: Any?) -> String? {
        guard var name = value as? String else { return nil }
        while name.hasSuffix(".") { name.removeLast() }
        return name.isEmpty ? nil : name
    }
}
