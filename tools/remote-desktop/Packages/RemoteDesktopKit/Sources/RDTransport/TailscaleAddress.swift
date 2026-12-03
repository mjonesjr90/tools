import Foundation

/// Recognises the address ranges Tailscale hands out.
public enum TailscaleAddress {
    /// True for an IP literal in `100.64.0.0/10` (the CGNAT range Tailscale uses for IPv4) or in
    /// `fd7a:115c:a1e0::/48` (Tailscale's IPv6 prefix). Anything that is not a plain IP literal is false.
    public static func isTailscale(_ address: String) -> Bool {
        if let bytes = ipv4Bytes(address) {
            return bytes[0] == 100 && (bytes[1] & 0xC0) == 64
        }
        if let bytes = ipv6Bytes(address) {
            return Array(bytes.prefix(6)) == [0xFD, 0x7A, 0x11, 0x5C, 0xA1, 0xE0]
        }
        return false
    }

    static func ipv4Bytes(_ address: String) -> [UInt8]? {
        var parsed = in_addr()
        guard address.utf8.count <= 15, inet_pton(AF_INET, address, &parsed) == 1 else { return nil }
        return withUnsafeBytes(of: parsed) { Array($0) }
    }

    static func ipv6Bytes(_ address: String) -> [UInt8]? {
        var parsed = in6_addr()
        // `inet_pton` accepts an interface scope (`%utun4`); a plain literal has none.
        guard address.utf8.count <= 45, !address.contains("%"), inet_pton(AF_INET6, address, &parsed) == 1 else { return nil }
        return withUnsafeBytes(of: parsed) { Array($0) }
    }
}
