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
