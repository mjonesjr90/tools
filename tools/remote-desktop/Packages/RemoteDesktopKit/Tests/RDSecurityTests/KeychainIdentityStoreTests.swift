import Foundation
import Security
import Testing
@testable import RDSecurity

/// Tests that write to a real Keychain run only with `RD_KEYCHAIN_TESTS=1`: an unsigned test
/// binary cannot use the data-protection Keychain, and a plain `swift test` should not touch the
/// login keychain. Items live under a `…tests.<uuid>` service and are deleted again.
let keychainTestsEnabled = ProcessInfo.processInfo.environment["RD_KEYCHAIN_TESTS"] == "1"

@Suite struct SoftwareKeyCodingTests {
    @Test func aSoftwareKeySurvivesExportAndImport() throws {
        let key = try P256Key.makeInMemory()
        let der = try CertificateFactory.selfSigned(commonName: "rd-agent", key: key)
        let restored = try P256Key.importPrivate(try P256Key.exportPrivate(key))
        // The restored key is the certificate's key.
        #expect(try TLSIdentity.make(certificateDER: der, privateKey: restored).certificateDER == der)
        #expect(!P256Key.isInSecureEnclave(restored))
    }

    @Test func garbageIsNotAKey() {
        #expect(throws: IdentityStoreError.self) { try P256Key.importPrivate(Data([1, 2, 3])) }
    }

    @Test func accessibilityMapsToThisDeviceOnlyClasses() {
        #expect(KeyAccessibility.whenUnlockedThisDeviceOnly.attribute == kSecAttrAccessibleWhenUnlockedThisDeviceOnly)
        #expect(
            KeyAccessibility.afterFirstUnlockThisDeviceOnly.attribute == kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly)
    }
}

@Suite(.enabled(if: keychainTestsEnabled), .serialized) struct KeychainIdentityStoreTests {
    static func roundTrip(dataProtection: Bool) throws {
        let service = "com.malcomjones.remotedesktop.tests.\(UUID().uuidString)"
        let store = KeychainIdentityStore(
            service: service, dataProtectionKeychain: dataProtection, accessibility: .afterFirstUnlockThisDeviceOnly)
        defer { try? store.delete() }

        let first = try store.loadOrCreate(commonName: "rd-agent")
        if !dataProtection { #expect(first.protection == .software) }
        let again = try store.loadOrCreate(commonName: "rd-agent")
        #expect(again.fingerprint == first.fingerprint)
        #expect(again.protection == first.protection)

        // A lost certificate is re-issued for the same key: a new fingerprint, no error.
        let items = KeychainItems(service: service, dataProtection: dataProtection, accessibility: .afterFirstUnlockThisDeviceOnly)
        try items.delete(account: "certificate")
        let reissued = try store.loadOrCreate(commonName: "rd-agent")
        #expect(reissued.fingerprint != first.fingerprint)
        #expect(try store.loadOrCreate(commonName: "rd-agent").fingerprint == reissued.fingerprint)

        try store.delete()
        #expect(try items.readAll().isEmpty)
        try store.delete()      // deleting nothing is fine
    }

    @Test func loginKeychainRoundTrip() throws {
        try Self.roundTrip(dataProtection: false)
    }

    /// Needs the Keychain entitlement, so it only runs inside a signed host.
    @Test(.enabled(if: KeychainIdentityStore.isDataProtectionKeychainAvailable))
    func dataProtectionKeychainRoundTrip() throws {
        try Self.roundTrip(dataProtection: true)
    }
}
