import Foundation
import Testing
@testable import RDSecurity

@Suite struct CertificateFingerprintTests {
    @Test func hexRoundTrip() throws {
        let bytes = (0..<32).map { UInt8($0 * 7 & 0xFF) }
        let fingerprint = try #require(CertificateFingerprint(bytes: bytes))
        #expect(CertificateFingerprint(hex: fingerprint.hex) == fingerprint)
    }

    @Test func acceptsColonSeparatedUppercase() throws {
        let colon = Array(repeating: "AB", count: 32).joined(separator: ":")
        let fingerprint = try #require(CertificateFingerprint(hex: colon))
        #expect(fingerprint.hex == String(repeating: "ab", count: 32))
    }

    @Test func rejectsWrongLength() {
        #expect(CertificateFingerprint(bytes: [1, 2, 3]) == nil)
        #expect(CertificateFingerprint(hex: "abcd") == nil)
    }

    @Test func base64URLRoundTrip() throws {
        let fingerprint = try #require(CertificateFingerprint(bytes: (0..<32).map { UInt8(255 - $0 * 5) }))
        let text = fingerprint.base64URL
        #expect(text.count == 43)
        #expect(!text.contains("=") && !text.contains("+") && !text.contains("/"))
        #expect(CertificateFingerprint(base64URL: text) == fingerprint)
        #expect(CertificateFingerprint(base64URL: text + "=") == nil)
        #expect(CertificateFingerprint(base64URL: String(text.dropLast())) == nil)
        #expect(CertificateFingerprint(base64URL: "") == nil)
        // 43 characters carry 258 bits; the two spare ones must be zero.
        let last = try #require(text.last)
        let spare = String(text.dropLast()) + (last == "B" ? "C" : "B")
        #expect(CertificateFingerprint(base64URL: spare) == nil)
    }

    @Test func shortDescriptionIsTheFirstEightBytes() throws {
        let bytes: [UInt8] = [0xA1, 0xB2, 0xC3, 0xD4, 0xE5, 0xF6, 0x07, 0x18] + Array(repeating: 0xFF, count: 24)
        #expect(try #require(CertificateFingerprint(bytes: bytes)).shortDescription == "A1B2 C3D4 E5F6 0718")
    }

    @Test func codesAsLowercaseHex() throws {
        let fingerprint = try #require(CertificateFingerprint(hex: String(repeating: "AB", count: 32)))
        let json = try JSONEncoder().encode([fingerprint])
        #expect(String(decoding: json, as: UTF8.self) == "[\"" + String(repeating: "ab", count: 32) + "\"]")
        #expect(try JSONDecoder().decode([CertificateFingerprint].self, from: json) == [fingerprint])
        #expect(throws: DecodingError.self) {
            try JSONDecoder().decode([CertificateFingerprint].self, from: Data("[\"abcd\"]".utf8))
        }
    }
}
