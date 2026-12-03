import Foundation
import Testing
@_spi(Insecure) @testable import RDSecurity

enum Fixture {
    /// Fixture-only passphrase for the committed test identity. Never used outside tests.
    static let passphrase = "rdkit-test-fixture"
    /// SHA-256 of the fixture's certificate, computed with `openssl x509 -outform der | shasum -a 256`.
    static let fingerprintHex = "9a321a793dd60fde986c67b00caefca0995b71a1e2800242b3f652a69803f561"

    static func identityData() throws -> Data {
        let url = try #require(Bundle.module.url(forResource: "test-identity", withExtension: "p12", subdirectory: "Fixtures"))
        return try Data(contentsOf: url)
    }
}

@Suite struct TLSIdentityTests {
    @Test func importsFixtureInMemory() throws {
        let identity = try TLSIdentity.importPKCS12(try Fixture.identityData(), passphrase: Fixture.passphrase)
        #expect(identity.certificateFingerprint.hex == Fixture.fingerprintHex)
        #expect(identity.certificateFingerprint == CertificateFingerprint(sha256OfDER: identity.certificateDER))
        #expect(!identity.certificateDER.isEmpty)
    }

    @Test func wrongPassphraseThrows() throws {
        let data = try Fixture.identityData()
        #expect(throws: TLSIdentityError.self) {
            try TLSIdentity.importPKCS12(data, passphrase: "wrong")
        }
    }

    @Test func garbageThrows() {
        #expect(throws: TLSIdentityError.self) {
            try TLSIdentity.importPKCS12(Data([0, 1, 2, 3]), passphrase: Fixture.passphrase)
        }
    }

    @Test func acceptAnyPeerAcceptsAnything() async {
        #expect(await InsecureAcceptAnyPeer().verify(certificateChain: []))
        #expect(await InsecureAcceptAnyPeer().verify(certificateChain: [Data([1, 2, 3])]))
    }

    @Test func insecureConfigurationDefaults() throws {
        let configuration = TLSConfiguration.insecure()
        #expect(configuration.identity == nil)
        #expect(!configuration.requireClientCertificate)
    }
}
