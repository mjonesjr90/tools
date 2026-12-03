import Foundation
import Security
import SwiftASN1
import Testing
import X509
@testable import RDSecurity

@Suite struct CertificateFactoryTests {
    @Test func certificateHasTheDesignedShape() throws {
        let key = try P256Key.makeInMemory()
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let der = try CertificateFactory.selfSigned(commonName: "rd-agent", key: key, now: now)

        let certificate = try Certificate(derEncoded: Array(der))
        #expect(certificate.version == .v3)
        #expect(certificate.subject == certificate.issuer)
        #expect(certificate.subject == (try DistinguishedName { CommonName("rd-agent") }))
        #expect(certificate.signatureAlgorithm == .ecdsaWithSHA256)
        #expect(abs(certificate.notValidBefore.timeIntervalSince(now) + 86_400) < 2)
        #expect(abs(certificate.notValidAfter.timeIntervalSince(now) - CertificateFactory.lifetime) < 2)
        #expect(try certificate.extensions.basicConstraints == .notCertificateAuthority)
        #expect(try certificate.extensions.keyUsage == KeyUsage(digitalSignature: true))
        #expect(try certificate.extensions.extendedKeyUsage == (try ExtendedKeyUsage([.serverAuth, .clientAuth])))
        #expect(certificate.extensions[oid: .X509ExtensionID.basicConstraints]?.critical == true)
        #expect(certificate.extensions[oid: .X509ExtensionID.keyUsage]?.critical == true)
        // Self-signed: the certificate's own key verifies it.
        #expect(certificate.publicKey.isValidSignature(certificate.signature, for: certificate))

        // Security.framework reads it too.
        let secCertificate = try #require(SecCertificateCreateWithData(nil, der as CFData))
        #expect(SecCertificateCopySubjectSummary(secCertificate) as String? == "rd-agent")
    }

    @Test func everyCertificateIsDifferent() throws {
        let key = try P256Key.makeInMemory()
        let first = try CertificateFactory.selfSigned(commonName: "rd-client", key: key)
        let second = try CertificateFactory.selfSigned(commonName: "rd-client", key: key)
        #expect(first != second)     // random serial numbers
    }

    @Test func aPublicKeyCannotSign() throws {
        let key = try #require(SecKeyCopyPublicKey(try P256Key.makeInMemory()))
        #expect(throws: CertificateFactoryError.self) {
            try CertificateFactory.selfSigned(commonName: "rd-agent", key: key)
        }
    }

    @Test func identityPairsCertificateAndKey() throws {
        let key = try P256Key.makeInMemory()
        let der = try CertificateFactory.selfSigned(commonName: "rd-agent", key: key)
        let identity = try TLSIdentity.make(certificateDER: der, privateKey: key)
        #expect(identity.certificateDER == der)
        #expect(identity.certificateFingerprint == CertificateFingerprint(sha256OfDER: der))
    }

    @Test func identityRefusesAKeyThatDoesNotMatch() throws {
        let der = try CertificateFactory.selfSigned(commonName: "rd-agent", key: try P256Key.makeInMemory())
        let other = try P256Key.makeInMemory()
        #expect(throws: TLSIdentityError.keyDoesNotMatchCertificate) {
            try TLSIdentity.make(certificateDER: der, privateKey: other)
        }
        #expect(throws: TLSIdentityError.invalidCertificate) {
            try TLSIdentity.make(certificateDER: Data([1, 2, 3]), privateKey: other)
        }
    }
}

@Suite struct EphemeralIdentityStoreTests {
    @Test func loadsTheSameIdentityUntilDeleted() throws {
        let store = EphemeralIdentityStore()
        let first = try store.loadOrCreate(commonName: "rd-client")
        #expect(first.protection == .software)
        #expect(try store.loadOrCreate(commonName: "rd-client").fingerprint == first.fingerprint)
        let copy = store
        #expect(try copy.loadOrCreate(commonName: "rd-client").fingerprint == first.fingerprint)
        try store.delete()
        #expect(try store.loadOrCreate(commonName: "rd-client").fingerprint != first.fingerprint)
    }

    @Test func twoStoresAreTwoIdentities() throws {
        let first = try EphemeralIdentityStore().loadOrCreate(commonName: "rd-client")
        let second = try EphemeralIdentityStore().loadOrCreate(commonName: "rd-client")
        #expect(first.fingerprint != second.fingerprint)
    }
}

@Suite struct PinnedPeerVerifierTests {
    @Test func trustsOnlyAPinnedLeaf() async throws {
        let pinned = Data("pinned certificate".utf8)
        let other = Data("another certificate".utf8)
        let verifier = PinnedPeerVerifier(fingerprints: [CertificateFingerprint(sha256OfDER: pinned)])
        #expect(await verifier.verify(certificateChain: [pinned]))
        #expect(await verifier.verify(certificateChain: [pinned, other]))
        #expect(!(await verifier.verify(certificateChain: [other])))
        // Only the leaf counts.
        #expect(!(await verifier.verify(certificateChain: [other, pinned])))
        #expect(!(await verifier.verify(certificateChain: [])))
        #expect(!(await PinnedPeerVerifier(fingerprints: []).verify(certificateChain: [pinned])))
    }

    @Test func clientConfigurationPinsAndPresents() async throws {
        let identity = try EphemeralIdentityStore().loadOrCreate(commonName: "rd-client").tls
        let agent = CertificateFingerprint(sha256OfDER: Data("agent".utf8))
        let configuration = TLSConfiguration.client(identity: identity, pinning: agent)
        #expect(configuration.identity?.certificateFingerprint == identity.certificateFingerprint)
        #expect(await configuration.verifier.verify(certificateChain: [Data("agent".utf8)]))
        #expect(!(await configuration.verifier.verify(certificateChain: [Data("someone else".utf8)])))
    }
}
