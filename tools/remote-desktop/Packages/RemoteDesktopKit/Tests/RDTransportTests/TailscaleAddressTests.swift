import Foundation
import Testing
@testable import RDTransport

@Suite struct TailscaleAddressTests {
    @Test(arguments: [
        ("100.63.255.255", false), ("100.64.0.0", true), ("100.101.102.103", true), ("100.127.255.255", true),
        ("100.128.0.0", false), ("10.0.0.1", false), ("192.168.1.10", false), ("127.0.0.1", false),
        ("fd7a:115c:a1e0::1", true), ("fd7a:115c:a1e0:ab12:4843:cd96:6265:6667", true), ("FD7A:115C:A1E0::2", true),
        ("fd7a:115c:a1e1::1", false), ("fd7a:115c:a1df:ffff::1", false), ("fe80::1", false), ("::1", false),
        ("", false), ("100.64.0", false), ("100.64.0.0.1", false), ("100.64.0.1:7300", false), ("100.64.0.1 ", false),
        ("fd7a:115c:a1e0::1%utun4", false), ("macbook.example.ts.net", false), ("100.064.000.001x", false),
    ])
    func recognisesOnlyTheTailscaleRanges(address: String, expected: Bool) {
        #expect(TailscaleAddress.isTailscale(address) == expected)
    }

    @Test func keepsOnlyTailscaleAddressesOnUtunIPv4First() {
        let addresses = [
            InterfaceAddress(interface: "lo0", address: "127.0.0.1", isIPv6: false),
            InterfaceAddress(interface: "en0", address: "192.168.1.20", isIPv6: false),
            // Carrier NAT on a tethered interface: the right range, the wrong interface.
            InterfaceAddress(interface: "en7", address: "100.72.1.1", isIPv6: false),
            InterfaceAddress(interface: "utun4", address: "fd7a:115c:a1e0::1234", isIPv6: true),
            InterfaceAddress(interface: "utun4", address: "fe80::1", isIPv6: true),
            InterfaceAddress(interface: "utun4", address: "100.101.102.103", isIPv6: false),
            // Another VPN on a utun, outside the range.
            InterfaceAddress(interface: "utun6", address: "10.8.0.2", isIPv6: false),
        ]
        #expect(
            LocalInterfaces.tailscale(from: addresses) == [
                InterfaceAddress(interface: "utun4", address: "100.101.102.103", isIPv6: false),
                InterfaceAddress(interface: "utun4", address: "fd7a:115c:a1e0::1234", isIPv6: true),
            ])
        #expect(LocalInterfaces.tailscale(from: []).isEmpty)
    }

    @Test func thisMachineHasALoopbackAddressWithoutScope() {
        let all = LocalInterfaces.all()
        #expect(all.contains(InterfaceAddress(interface: "lo0", address: "127.0.0.1", isIPv6: false)))
        #expect(all.allSatisfy { !$0.address.contains("%") && !$0.address.isEmpty })
        #expect(LocalInterfaces.allAddresses() == all.map(\.address))
    }
}
