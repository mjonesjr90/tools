import Darwin

enum TailscaleAddresses {
    /// IPv4 addresses in Tailscale's CGNAT range 100.64.0.0/10.
    static func current() -> [String] {
        var head: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&head) == 0, let first = head else { return [] }
        defer { freeifaddrs(head) }
        var result: [String] = []
        for entry in sequence(first: first, next: { $0.pointee.ifa_next }) {
            guard let sockaddr = entry.pointee.ifa_addr, sockaddr.pointee.sa_family == UInt8(AF_INET) else { continue }
            let address = sockaddr.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { UInt32(bigEndian: $0.pointee.sin_addr.s_addr) }
            guard address >> 22 == (100 << 2 | 1) else { continue }   // 100.64/10
            let octets = [address >> 24, address >> 16 & 0xFF, address >> 8 & 0xFF, address & 0xFF]
            result.append(octets.map(String.init).joined(separator: "."))
        }
        return Array(Set(result)).sorted()
    }
}
