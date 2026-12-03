import Foundation
import Testing
@testable import RDSecurity

enum PairingSamples {
    static let token = PairingToken(bytes: Array(0..<16))!
    static let fingerprint = CertificateFingerprint(bytes: (0..<32).map { UInt8(truncatingIfNeeded: 200 + $0 * 3) })!
    static let full = PairingPayload(
        address: "100.101.102.103", hostName: "macbook-pro.example.ts.net", port: 7300, token: token,
        fingerprint: fingerprint, agentName: "MacBook Pro")
    static var tokenText: String { token.base64URL }
    static var fingerprintText: String { fingerprint.base64URL }
    /// A valid code with the given query, for breaking one field at a time.
    static func code(
        a: String? = "a=100.101.102.103", t: String? = nil, f: String? = nil, extra: [String] = []
    ) -> String {
        let parts = [a, t ?? "t=\(tokenText)", f ?? "f=\(fingerprintText)"].compactMap { $0 } + extra
        return "rdpair:1?" + parts.filter { !$0.isEmpty }.joined(separator: "&")
    }
}

@Suite struct PairingTokenTests {
    @Test func isSixteenBytesOfBase64URL() throws {
        let token = PairingSamples.token
        #expect(token.base64URL == "AAECAwQFBgcICQoLDA0ODw")
        #expect(token.base64URL.count == 22)
        #expect(PairingToken(base64URL: token.base64URL) == token)
        #expect(PairingToken(bytes: Array(0..<15)) == nil)
        #expect(PairingToken(bytes: Array(0..<17)) == nil)
        #expect(PairingToken(base64URL: "AAECAwQFBgcICQoLDA0ODw==") == nil)
        #expect(PairingToken(base64URL: "AAECAwQFBgcICQoLDA0OD") == nil)
        #expect(PairingToken(base64URL: "") == nil)
    }

    @Test func comparesByValue() {
        var other = Array(0..<16) as [UInt8]
        other[15] ^= 1
        #expect(PairingSamples.token != PairingToken(bytes: other)!)
        #expect(PairingSamples.token == PairingToken(bytes: Array(0..<16))!)
    }

    @Test func randomTokensDiffer() {
        let tokens = (0..<50).map { _ in PairingToken.random().base64URL }
        #expect(Set(tokens).count == 50)
    }

    @Test func neverPrintsItself() {
        let token = PairingSamples.token
        for text in ["\(token)", String(describing: token), String(reflecting: token), "\(PairingSamples.full)", "\([token])"] {
            #expect(!text.contains(token.base64URL))
            #expect(!text.contains("0, 1, 2, 3"))
        }
    }
}

@Suite struct PairingPayloadTests {
    @Test func textHasTheDocumentedShape() {
        #expect(
            PairingSamples.full.text
                == "rdpair:1?a=100.101.102.103&h=macbook-pro.example.ts.net&p=7300&t=\(PairingSamples.tokenText)"
                + "&f=\(PairingSamples.fingerprintText)&n=MacBook%20Pro")
        #expect(PairingSamples.full.text.utf8.count < 200)
    }

    @Test func roundTrips() throws {
        #expect(try PairingPayload(parsing: PairingSamples.full.text) == PairingSamples.full)
        let minimal = PairingPayload(
            address: "100.64.0.1", port: 9000, token: PairingSamples.token, fingerprint: PairingSamples.fingerprint)
        #expect(minimal.text == "rdpair:1?a=100.64.0.1&p=9000&t=\(PairingSamples.tokenText)&f=\(PairingSamples.fingerprintText)")
        #expect(try PairingPayload(parsing: minimal.text) == minimal)
        var named = PairingSamples.full
        named.agentName = "Mälcom’s Mac & “Studio” 100% = 🖥️"
        #expect(try PairingPayload(parsing: named.text) == named)
    }

    @Test func defaultsAndTolerance() throws {
        // No port: the default. Unknown keys and surrounding whitespace are ignored, order is free.
        let text = "  rdpair:1?z=later&f=\(PairingSamples.fingerprintText)&t=\(PairingSamples.tokenText)&a=100.101.102.103&x\n"
        let payload = try PairingPayload(parsing: text)
        #expect(payload.port == 7300)
        #expect(payload.hostName == nil && payload.agentName == nil)
        #expect(payload.token == PairingSamples.token)
        #expect(payload.fingerprint == PairingSamples.fingerprint)
    }

    @Test(arguments: ["", "hello", "https://example.com/?a=100.64.0.1", "RDPAIR:1?a=100.64.0.1", "rdpair", "otpauth://totp/x"])
    func otherTextIsNotAPairingCode(text: String) {
        #expect(throws: PairingPayloadError.notAPairingCode) { try PairingPayload(parsing: text) }
    }

    @Test(arguments: ["rdpair:2?a=100.64.0.1", "rdpair:", "rdpair:?a=1", "rdpair:1x?a=1", "rdpair:01?a=1", "rdpair:1&a=100.64.0.1"])
    func otherVersionsAreRefused(text: String) {
        #expect(throws: PairingPayloadError.unsupportedVersion) { try PairingPayload(parsing: text) }
    }

    @Test(arguments: [
        nil, "a=", "a=127.0.0.1", "a=192.168.1.5", "a=100.63.255.255", "a=100.128.0.1", "a=100.64.0", "a=100.64.0.1.2",
        "a=100.064.0.1", "a=100.64.0.256", "a=fd7a:115c:a1e0::1", "a=fd7a%3A115c%3Aa1e0%3A%3A1", "a=mac.example.ts.net",
        "a=100.64.0.1%20", "a=100.64.0.1&a=100.64.0.1", "a",
    ] as [String?])
    func badAddresses(a: String?) {
        #expect(throws: PairingPayloadError.invalid(.address)) { try PairingPayload(parsing: PairingSamples.code(a: a)) }
    }

    @Test(arguments: [
        "", "t=", "t=AAECAwQFBgcICQoLDA0OD", "t=AAECAwQFBgcICQoLDA0ODw8", "t=AAECAwQFBgcICQoLDA0ODw%3D%3D",
        "t=AAECAwQFBgcICQoLDA0OD+", "t=AAECAwQFBgcICQoLDA0ODx", "t=AAECAwQFBgcICQoLDA0ODw&t=AAECAwQFBgcICQoLDA0ODw",
    ])
    func badTokens(t: String) {
        #expect(throws: PairingPayloadError.invalid(.token)) { try PairingPayload(parsing: PairingSamples.code(t: t)) }
    }

    @Test(arguments: ["", "f=", "f=abc", "f=AAECAwQFBgcICQoLDA0ODw"])
    func badFingerprints(f: String) {
        #expect(throws: PairingPayloadError.invalid(.fingerprint)) { try PairingPayload(parsing: PairingSamples.code(f: f)) }
        let long = "f=" + PairingSamples.fingerprintText + "A"
        #expect(throws: PairingPayloadError.invalid(.fingerprint)) { try PairingPayload(parsing: PairingSamples.code(f: long)) }
    }

    @Test(arguments: ["p=", "p=0", "p=65536", "p=-1", "p=+80", "p=7300x", "p=7300&p=7300"])
    func badPorts(p: String) {
        #expect(throws: PairingPayloadError.invalid(.port)) { try PairingPayload(parsing: PairingSamples.code(extra: [p])) }
    }

    @Test(arguments: ["h=", "h=-mac.ts.net", "h=mac..ts.net", "h=mac_1.ts.net", "h=mac%20pro.ts.net", "h=mac.ts.net%2F", "h=a&h=b"])
    func badHostNames(h: String) {
        #expect(throws: PairingPayloadError.invalid(.hostName)) { try PairingPayload(parsing: PairingSamples.code(extra: [h])) }
    }

    @Test func badAgentNames() {
        let tooLong = "n=" + String(repeating: "a", count: 65)
        for n in ["n=", tooLong, "n=Mac%0APro", "n=Mac%00", "n=Mac%2", "n=Mac%ZZ", "n=Mac Pro", "n=%FF%FE", "n=a&n=b"] {
            #expect(throws: PairingPayloadError.invalid(.agentName)) {
                try PairingPayload(parsing: PairingSamples.code(extra: [n]))
            }
        }
        // Exactly 64 characters is fine, whatever they are.
        let name = String(repeating: "é", count: 64)
        var payload = PairingPayload(
            address: "100.64.0.1", token: PairingSamples.token, fingerprint: PairingSamples.fingerprint, agentName: name)
        #expect(payload.text.utf8.count <= PairingPayload.maxLength)
        #expect((try? PairingPayload(parsing: payload.text))?.agentName == name)
        // A name that would push the code past its limit is cut to what fits.
        payload.hostName = "a-rather-long-machine-name.some-tailnet-name.ts.net"
        payload.agentName = String(repeating: "🖥", count: 64)
        #expect(payload.text.utf8.count <= PairingPayload.maxLength)
        let cut = try? PairingPayload(parsing: payload.text)
        #expect(cut?.agentName?.isEmpty == false)
        #expect(cut?.agentName.map { payload.agentName?.hasPrefix($0) } == true)
        // A longer name is cut when the code is made.
        payload.agentName = String(repeating: "x", count: 100)
        #expect((try? PairingPayload(parsing: payload.text))?.agentName == String(repeating: "x", count: 64))
    }

    @Test func overLongInputIsRefusedBeforeParsing() {
        let padding = "&z=" + String(repeating: "0", count: 512)
        #expect(throws: PairingPayloadError.invalid(.length)) { try PairingPayload(parsing: PairingSamples.full.text + padding) }
        // Just under the limit still parses.
        let room = PairingPayload.maxLength - PairingSamples.full.text.utf8.count - 3
        let fits = PairingSamples.full.text + "&z=" + String(repeating: "0", count: room)
        #expect(fits.utf8.count == PairingPayload.maxLength)
        #expect((try? PairingPayload(parsing: fits)) == PairingSamples.full)
    }
}
