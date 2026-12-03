import Foundation

/// One address of one network interface of this machine.
public struct InterfaceAddress: Sendable, Equatable {
    /// The BSD name, e.g. `en0` or `utun4`.
    public var interface: String
    /// An IP literal without interface scope.
    public var address: String
    public var isIPv6: Bool

    public init(interface: String, address: String, isIPv6: Bool) {
        self.interface = interface
        self.address = address
        self.isIPv6 = isIPv6
    }
}

/// This machine's own addresses.
public enum LocalInterfaces {
    /// Every IPv4 and IPv6 address of every interface (`getifaddrs`).
    public static func all() -> [InterfaceAddress] {
        var first: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&first) == 0, let first else { return [] }
        defer { freeifaddrs(first) }
        var result: [InterfaceAddress] = []
        for entry in sequence(first: first, next: { $0.pointee.ifa_next }) {
            guard let socketAddress = entry.pointee.ifa_addr else { continue }
            let family = Int32(socketAddress.pointee.sa_family)
            guard family == AF_INET || family == AF_INET6 else { continue }
            var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            guard
                getnameinfo(
                    socketAddress, socklen_t(socketAddress.pointee.sa_len), &host, socklen_t(host.count), nil, 0,
                    NI_NUMERICHOST) == 0
            else { continue }
            var text = String(decoding: host.prefix { $0 != 0 }.map(UInt8.init(bitPattern:)), as: UTF8.self)
            // Link-local IPv6 comes back as `fe80::1%en0`.
            if let scope = text.firstIndex(of: "%") { text = String(text[..<scope]) }
            result.append(
                InterfaceAddress(interface: String(cString: entry.pointee.ifa_name), address: text, isIPv6: family == AF_INET6))
        }
        return result
    }

    public static func allAddresses() -> [String] {
        all().map(\.address)
    }

    /// Tailscale-range addresses on a `utun` interface, IPv4 first.
    ///
    /// The interface check keeps out a carrier-NAT address (the same `100.64.0.0/10` range) on a
    /// cellular or tethered interface.
    public static func tailscale(from addresses: [InterfaceAddress] = all()) -> [InterfaceAddress] {
        let matching = addresses.filter { $0.interface.hasPrefix("utun") && TailscaleAddress.isTailscale($0.address) }
        return matching.filter { !$0.isIPv6 } + matching.filter(\.isIPv6)
    }
}
