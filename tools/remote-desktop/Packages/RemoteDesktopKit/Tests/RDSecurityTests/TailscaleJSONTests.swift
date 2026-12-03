import Foundation
import Testing
@testable import RDSecurity

/// Fixtures are made-up data in the shape Tailscale 1.104 prints (key names checked against the real tool).
@Suite struct TailscaleJSONTests {
    static func fixture(_ name: String) throws -> Data {
        let url = try #require(Bundle.module.url(forResource: name, withExtension: "json", subdirectory: "Fixtures"))
        return try Data(contentsOf: url)
    }

    @Test func whoisOfAUsersDevice() throws {
        let peer = try TailscaleJSON.parseWhois(try Self.fixture("tailscale-whois-user"))
        #expect(
            peer == TailscalePeer(nodeID: "nEXAMPLEphone11CNTRL", nodeName: "example-phone", userID: 4_242_424_242_424_242, tags: []))
    }

    @Test func whoisOfATaggedNode() throws {
        let peer = try TailscaleJSON.parseWhois(try Self.fixture("tailscale-whois-tagged"))
        #expect(peer.tags == ["tag:server", "tag:ci"])
        // No computed name: the DNS name without its trailing dot.
        #expect(peer.nodeName == "example-server.tail0000.ts.net")
        #expect(peer.userID == 9_999_999_999_999_999)
    }

    @Test(arguments: [
        ("peer not found\n", "not a JSON object"), ("", "not a JSON object"), ("[1,2]", "not a JSON object"),
        (#"{"UserProfile":{"ID":1}}"#, "Node"), (#"{"Node":{"User":1}}"#, "Node.StableID"),
        (#"{"Node":{"StableID":"","User":1}}"#, "Node.StableID"), (#"{"Node":{"StableID":"n1"}}"#, "Node.User"),
        (#"{"Node":{"StableID":"n1","User":"1"}}"#, "Node.User"), (#"{"Node":{"StableID":"n1","User":true}}"#, "Node.User"),
        (#"{"Node":{"StableID":"n1","User":1.5}}"#, "Node.User"),
    ])
    func whoisThatCannotBeTrusted(json: String, field: String) {
        #expect(throws: TailscaleJSONError.malformed(field)) { try TailscaleJSON.parseWhois(Data(json.utf8)) }
    }

    @Test func whoisNeedsOnlyTheFieldsOfTheCheck() throws {
        let peer = try TailscaleJSON.parseWhois(Data(#"{"Node":{"StableID":"n1","User":7}}"#.utf8))
        #expect(peer == TailscalePeer(nodeID: "n1", nodeName: "n1", userID: 7, tags: []))
    }

    @Test func statusWhileRunning() throws {
        let own = try TailscaleJSON.parseStatus(try Self.fixture("tailscale-status-running"))
        #expect(
            own == TailscaleSelf(
                userID: 4_242_424_242_424_242, addresses: ["100.64.0.1", "fd7a:115c:a1e0::1"],
                dnsName: "example-mac.tail0000.ts.net", running: true))
    }

    @Test func statusWhileStopped() throws {
        let own = try TailscaleJSON.parseStatus(try Self.fixture("tailscale-status-stopped"))
        #expect(own == TailscaleSelf(userID: 4_242_424_242_424_242, addresses: [], dnsName: nil, running: false))
    }

    @Test func statusThatCannotBeTrusted() {
        #expect(throws: TailscaleJSONError.malformed("Self")) { try TailscaleJSON.parseStatus(Data(#"{"BackendState":"Running"}"#.utf8)) }
        #expect(throws: TailscaleJSONError.malformed("Self.UserID")) {
            try TailscaleJSON.parseStatus(Data(#"{"BackendState":"Running","Self":{"TailscaleIPs":[]}}"#.utf8))
        }
        #expect(throws: TailscaleJSONError.self) { try TailscaleJSON.parseStatus(Data("Tailscale is stopped.".utf8)) }
    }

    // MARK: Path

    @Test func aPeerWithACurrentAddressIsDirect() throws {
        let status = try Self.fixture("tailscale-status-peers")
        #expect(try TailscaleJSON.parsePath(status, peerAddress: "100.64.0.2") == TailscalePath(isDirect: true))
        #expect(try TailscaleJSON.parsePath(status, peerAddress: "fd7a:115c:a1e0::2") == TailscalePath(isDirect: true))
    }

    @Test func aPeerWithoutOneIsRelayedThroughItsRegion() throws {
        let status = try Self.fixture("tailscale-status-peers")
        let relayed = TailscalePath(isDirect: false, relayRegion: "fra")
        #expect(try TailscaleJSON.parsePath(status, peerAddress: "100.64.0.3") == relayed)
        // Another spelling of the same IPv6 address.
        #expect(try TailscaleJSON.parsePath(status, peerAddress: "fd7a:115c:a1e0::3") == relayed)
    }

    @Test func anUnknownPathIsNil() throws {
        let status = try Self.fixture("tailscale-status-peers")
        // Neither an address nor a relay; no such peer; this Mac itself; not an address.
        for address in ["100.64.0.4", "100.64.0.99", "100.64.0.1", "example-phone", "", "fe80::1%en0"] {
            #expect(try TailscaleJSON.parsePath(status, peerAddress: address) == nil)
        }
        // A status without peers.
        #expect(try TailscaleJSON.parsePath(try Self.fixture("tailscale-status-stopped"), peerAddress: "100.64.0.2") == nil)
        #expect(try TailscaleJSON.parsePath(Data(#"{"Peer":[1,2]}"#.utf8), peerAddress: "100.64.0.2") == nil)
        #expect(try TailscaleJSON.parsePath(Data(#"{"Peer":{"k":7,"l":{"TailscaleIPs":"100.64.0.2"}}}"#.utf8), peerAddress: "100.64.0.2") == nil)
    }

    @Test func aStatusThatIsNotJSONHasNoPath() {
        for text in ["", "Tailscale is stopped.", "[1,2]"] {
            #expect(throws: TailscaleJSONError.malformed("not a JSON object")) {
                try TailscaleJSON.parsePath(Data(text.utf8), peerAddress: "100.64.0.2")
            }
        }
    }
}

#if os(macOS)
@Suite struct TailscaleCLITests {
    /// A stand-in for the tool: a shell script that prints what a test tells it to.
    static func script(_ body: String) throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("rdkit-fake-tailscale-\(UUID().uuidString).sh")
        try Data(("#!/bin/sh\n" + body + "\n").utf8).write(to: url)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
        return url
    }

    @Test func readsWhoisAndStatusFromTheTool() async throws {
        let whois = String(decoding: try TailscaleJSONTests.fixture("tailscale-whois-user"), as: UTF8.self)
        let status = String(decoding: try TailscaleJSONTests.fixture("tailscale-status-running"), as: UTF8.self)
        let counter = FileManager.default.temporaryDirectory.appendingPathComponent("rdkit-count-\(UUID().uuidString)")
        let tool = try Self.script(
            """
            echo run >> '\(counter.path)'
            if [ "$1" = whois ] && [ "$2" = --json ] && [ "$3" = 100.64.0.2 ]; then cat <<'JSON'
            \(whois)
            JSON
            elif [ "$1" = whois ]; then echo "peer not found" >&2; exit 1
            elif [ "$1" = status ]; then cat <<'JSON'
            \(status)
            JSON
            else exit 2; fi
            """)
        defer {
            try? FileManager.default.removeItem(at: tool)
            try? FileManager.default.removeItem(at: counter)
        }
        let cli = TailscaleCLI(executable: tool)
        guard case .peer(let peer) = await cli.whois(address: "100.64.0.2") else {
            Issue.record("expected a peer")
            return
        }
        #expect(peer.nodeID == "nEXAMPLEphone11CNTRL")
        #expect(await cli.whois(address: "100.64.0.99") == .notFound)
        #expect(await cli.status()?.dnsName == "example-mac.tail0000.ts.net")

        // Answers are cached: asking again starts no process.
        _ = await cli.whois(address: "100.64.0.2")
        _ = await cli.whois(address: "100.64.0.99")
        _ = await cli.status()
        let runs = try String(contentsOf: counter, encoding: .utf8).split(separator: "\n").count
        #expect(runs == 3)
    }

    @Test func onlyAnIPLiteralReachesTheTool() async throws {
        let marker = FileManager.default.temporaryDirectory.appendingPathComponent("rdkit-marker-\(UUID().uuidString)")
        let tool = try Self.script("touch '\(marker.path)'; echo '{}'")
        defer { try? FileManager.default.removeItem(at: tool) }
        let cli = TailscaleCLI(executable: tool)
        for address in ["", "example.ts.net", "100.64.0.2; rm -rf /", "--help", "100.64.0.2 --json", "fe80::1%en0"] {
            #expect(await cli.whois(address: address) == .unavailable("not an IP address"))
        }
        #expect(!FileManager.default.fileExists(atPath: marker.path))
    }

    @Test func aToolThatFailsHangsOrBabblesIsUnavailable() async throws {
        let failing = try Self.script("echo 'something else went wrong' >&2; exit 3")
        let babbling = try Self.script("echo 'Tailscale is not running'")
        let hanging = try Self.script("sleep 30")
        defer { for url in [failing, babbling, hanging] { try? FileManager.default.removeItem(at: url) } }

        #expect(await TailscaleCLI(executable: failing).whois(address: "100.64.0.2") == .unavailable("exit 3"))
        #expect(await TailscaleCLI(executable: babbling).whois(address: "100.64.0.2") == .unavailable("unexpected output"))
        #expect(await TailscaleCLI(executable: babbling).status() == nil)
        let clock = ContinuousClock()
        let start = clock.now
        #expect(await TailscaleCLI(executable: hanging, timeout: .milliseconds(200)).whois(address: "100.64.0.2") == .unavailable("timed out"))
        #expect(clock.now - start < .seconds(5) * ciSlack)

        let missing = TailscaleCLI(executable: URL(fileURLWithPath: "/nonexistent/tailscale"))
        #expect(await missing.whois(address: "100.64.0.2") == .unavailable("could not start the tool"))
        #expect(await missing.status() == nil)
    }

    @Test func thePathIsAskedEveryTime() async throws {
        let status = String(decoding: try TailscaleJSONTests.fixture("tailscale-status-peers"), as: UTF8.self)
        let counter = FileManager.default.temporaryDirectory.appendingPathComponent("rdkit-count-\(UUID().uuidString)")
        let tool = try Self.script(
            """
            echo run >> '\(counter.path)'
            if [ "$1" = status ] && [ "$2" = --json ]; then cat <<'JSON'
            \(status)
            JSON
            else exit 2; fi
            """)
        defer {
            try? FileManager.default.removeItem(at: tool)
            try? FileManager.default.removeItem(at: counter)
        }
        let cli = TailscaleCLI(executable: tool)
        #expect(await cli.path(of: "100.64.0.2") == TailscalePath(isDirect: true))
        #expect(await cli.path(of: "100.64.0.3") == TailscalePath(isDirect: false, relayRegion: "fra"))
        #expect(await cli.path(of: "100.64.0.99") == nil)
        #expect(try String(contentsOf: counter, encoding: .utf8).split(separator: "\n").count == 3)
        // Not an address: the tool is not started.
        #expect(await cli.path(of: "example-phone") == nil)
        #expect(try String(contentsOf: counter, encoding: .utf8).split(separator: "\n").count == 3)
        #expect(await TailscaleCLI(executable: URL(fileURLWithPath: "/nonexistent/tailscale")).path(of: "100.64.0.2") == nil)
    }

    @Test func aFailureIsNotCached() async throws {
        let flag = FileManager.default.temporaryDirectory.appendingPathComponent("rdkit-flag-\(UUID().uuidString)")
        let whois = String(decoding: try TailscaleJSONTests.fixture("tailscale-whois-user"), as: UTF8.self)
        let tool = try Self.script(
            """
            if [ -f '\(flag.path)' ]; then cat <<'JSON'
            \(whois)
            JSON
            else exit 1; fi
            """)
        defer {
            try? FileManager.default.removeItem(at: tool)
            try? FileManager.default.removeItem(at: flag)
        }
        let cli = TailscaleCLI(executable: tool)
        #expect(await cli.whois(address: "100.64.0.2") == .unavailable("exit 1"))
        try Data().write(to: flag)
        guard case .peer = await cli.whois(address: "100.64.0.2") else {
            Issue.record("expected a peer once the tool works")
            return
        }
    }

    /// Against the Tailscale installed on this Mac. Off by default: CI has none.
    @Test(.enabled(if: ProcessInfo.processInfo.environment["RD_TAILSCALE_TESTS"] == "1"))
    func theRealToolAnswers() async throws {
        let cli = TailscaleCLI()
        #expect(cli.executable != nil)
        let own = try #require(await cli.status())
        #expect(own.running)
        let address = try #require(own.addresses.first)
        // This Mac asking about itself: the same user.
        guard case .peer(let peer) = await cli.whois(address: address) else {
            Issue.record("whois did not return a peer")
            return
        }
        #expect(peer.userID == own.userID)
        #expect(await cli.whois(address: "100.127.255.254") == .notFound)
    }
}
#endif
