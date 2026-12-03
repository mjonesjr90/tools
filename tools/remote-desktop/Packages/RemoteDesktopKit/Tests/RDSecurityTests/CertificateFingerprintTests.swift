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
}
