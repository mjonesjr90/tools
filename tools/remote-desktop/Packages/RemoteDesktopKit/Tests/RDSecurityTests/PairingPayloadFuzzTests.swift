import Foundation
import Testing
@testable import RDSecurity

/// A small deterministic generator so a failing fuzz case can be reproduced from its seed.
struct SplitMix64: RandomNumberGenerator {
    var state: UInt64
    init(seed: UInt64) { state = seed }
    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
}

@Suite struct PairingPayloadFuzzTests {
    /// Whatever parses must say the same thing again after a round trip through `text`.
    static func checkStable(_ text: String) {
        guard let payload = try? PairingPayload(parsing: text) else { return }
        #expect((try? PairingPayload(parsing: payload.text)) == payload, "unstable: \(text.debugDescription)")
        #expect(payload.address.hasPrefix("100."))
    }

    @Test(arguments: 0..<20 as Range<UInt64>)
    func randomBytesNeverCrash(seed: UInt64) {
        var rng = SplitMix64(seed: seed)
        for _ in 0..<200 {
            let bytes = (0..<Int.random(in: 0...700, using: &rng)).map { _ in UInt8.random(in: 0...255, using: &rng) }
            Self.checkStable(String(decoding: bytes, as: UTF8.self))
            // And the same noise behind a valid prefix, so the field parsers see it.
            Self.checkStable("rdpair:1?" + String(decoding: bytes.prefix(400), as: UTF8.self))
        }
    }

    @Test(arguments: 0..<20 as Range<UInt64>)
    func mutatedCodesNeverYieldAnotherToken(seed: UInt64) throws {
        var rng = SplitMix64(seed: 1000 + seed)
        let original = PairingSamples.full
        let valid = Array(original.text.utf8)
        let tokenStart = try #require(original.text.range(of: "&t=")).upperBound.utf16Offset(in: original.text)
        let tokenRange = tokenStart..<(tokenStart + 22)
        let alphabet = Array("abcXYZ019-_.~%&=?:/ +é\u{0}".utf8)
        for _ in 0..<500 {
            var bytes = valid
            var touchedToken = false
            for _ in 0..<Int.random(in: 1...3, using: &rng) {
                let index = Int.random(in: 0..<bytes.count, using: &rng)
                switch Int.random(in: 0..<3, using: &rng) {
                case 0: bytes[index] = alphabet.randomElement(using: &rng)!
                case 1: bytes.insert(alphabet.randomElement(using: &rng)!, at: index)
                default: bytes.remove(at: index)
                }
                // Anything at or before the end of the token can move or change it.
                if index < tokenRange.upperBound { touchedToken = true }
            }
            let text = String(decoding: bytes, as: UTF8.self)
            Self.checkStable(text)
            guard let parsed = try? PairingPayload(parsing: text), !touchedToken else { continue }
            #expect(parsed.token == original.token, "token changed: \(text.debugDescription)")
        }
    }
}
