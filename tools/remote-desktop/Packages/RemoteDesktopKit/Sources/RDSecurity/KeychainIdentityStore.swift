import Foundation
import Security

/// The device's TLS identity, kept in the Keychain (docs/M3-DESIGN.md §2.4).
///
/// `loadOrCreate` tries, in order, and remembers nothing but what is in the Keychain:
/// 1. a permanent **Secure Enclave** key (data-protection Keychain, `preferSecureEnclave`);
/// 2. a permanent **software** key in the data-protection Keychain (the Simulator, a Mac without
///    a Secure Enclave, or a device where 1 failed);
/// 3. with `dataProtectionKeychain == false` (a Mac without the Keychain entitlement): a software
///    key stored as a generic-password item in the login keychain.
///
/// The certificate is a generic-password item of the same service in the same keychain.
public struct KeychainIdentityStore: IdentityStore {
    public let service: String
    public let dataProtectionKeychain: Bool
    public let accessibility: KeyAccessibility
    public let preferSecureEnclave: Bool

    /// - Parameters:
    ///   - service: Names the items, e.g. `"com.malcomjones.remotedesktop.agent.identity"`.
    ///   - dataProtectionKeychain: iOS: always true. Mac: true only with the Keychain entitlement;
    ///     pass `KeychainIdentityStore.isDataProtectionKeychainAvailable`.
    ///   - accessibility: `.whenUnlockedThisDeviceOnly` on iOS, `.afterFirstUnlockThisDeviceOnly` on the Mac.
    public init(
        service: String, dataProtectionKeychain: Bool, accessibility: KeyAccessibility, preferSecureEnclave: Bool = true
    ) {
        self.service = service
        self.dataProtectionKeychain = dataProtectionKeychain
        self.accessibility = accessibility
        self.preferSecureEnclave = preferSecureEnclave
    }

    /// Whether this process may use the data-protection Keychain: always on iOS, on the Mac only
    /// with the `keychain-access-groups` entitlement. Probes by adding and removing an empty marker item.
    public static var isDataProtectionKeychainAvailable: Bool { KeychainItems.isDataProtectionAvailable }

    private static let certificateAccount = "certificate"
    private static let softwareKeyAccount = "private-key"

    private var items: KeychainItems {
        KeychainItems(service: service, dataProtection: dataProtectionKeychain, accessibility: accessibility)
    }

    private var keyTag: Data { Data((service + ".key").utf8) }

    public func loadOrCreate(commonName: String) throws(IdentityStoreError) -> DeviceIdentity {
        let key: SecKey
        let protection: KeyProtection
        if let existing = try loadKey() {
            (key, protection) = existing
            if let der = try wrap({ () throws(KeychainError) in try items.read(account: Self.certificateAccount) }),
                let identity = try? DeviceIdentity.assemble(certificateDER: der, key: key, protection: protection)
            {
                return identity
            }
            // The key is there but its certificate is missing or belongs to another key. A new
            // certificate means a new fingerprint (every pairing is dead), but the key stays usable.
        } else {
            (key, protection) = try createKey()
        }
        let made = try DeviceIdentity.make(commonName: commonName, key: key, protection: protection)
        try wrap { () throws(KeychainError) in try items.write(made.certificateDER, account: Self.certificateAccount) }
        return made.identity
    }

    public func delete() throws(IdentityStoreError) {
        if dataProtectionKeychain {
            let status = SecItemDelete(keyQuery() as CFDictionary)
            guard status == errSecSuccess || status == errSecItemNotFound else {
                throw .keychain(status: status, operation: "delete key")
            }
        }
        try wrap { () throws(KeychainError) in
            try items.delete(account: Self.softwareKeyAccount)
            try items.delete(account: Self.certificateAccount)
        }
    }

    // MARK: Keys

    private func keyQuery() -> [CFString: Any] {
        [
            kSecClass: kSecClassKey,
            kSecAttrKeyClass: kSecAttrKeyClassPrivate,
            kSecAttrKeyType: kSecAttrKeyTypeECSECPrimeRandom,
            kSecAttrApplicationTag: keyTag,
            kSecUseDataProtectionKeychain: true,
        ]
    }

    private func loadKey() throws(IdentityStoreError) -> (SecKey, KeyProtection)? {
        if dataProtectionKeychain {
            var query = keyQuery()
            query[kSecReturnRef] = true
            query[kSecMatchLimit] = kSecMatchLimitOne
            var result: CFTypeRef?
            let status = SecItemCopyMatching(query as CFDictionary, &result)
            if status == errSecItemNotFound { return nil }
            guard status == errSecSuccess, let result, CFGetTypeID(result) == SecKeyGetTypeID() else {
                throw .keychain(status: status, operation: "find key")
            }
            let key = result as! SecKey
            return (key, P256Key.isInSecureEnclave(key) ? .secureEnclave : .software)
        }
        guard let data = try wrap({ () throws(KeychainError) in try items.read(account: Self.softwareKeyAccount) })
        else { return nil }
        return (try P256Key.importPrivate(data), .software)
    }

    private func createKey() throws(IdentityStoreError) -> (SecKey, KeyProtection) {
        guard dataProtectionKeychain else {
            let key = try P256Key.makeInMemory()
            let data = try P256Key.exportPrivate(key)
            try wrap { () throws(KeychainError) in try items.write(data, account: Self.softwareKeyAccount) }
            return (key, .software)
        }
        if preferSecureEnclave, let key = try? makePermanentKey(secureEnclave: true) {
            return (key, .secureEnclave)
        }
        return (try makePermanentKey(secureEnclave: false), .software)
    }

    private func makePermanentKey(secureEnclave: Bool) throws(IdentityStoreError) -> SecKey {
        var privateAttributes: [CFString: Any] = [
            kSecAttrIsPermanent: true,
            kSecAttrApplicationTag: keyTag,
        ]
        var attributes: [CFString: Any] = [
            kSecAttrKeyType: kSecAttrKeyTypeECSECPrimeRandom,
            kSecAttrKeySizeInBits: 256,
            kSecUseDataProtectionKeychain: true,
        ]
        if secureEnclave {
            var error: Unmanaged<CFError>?
            guard
                let access = SecAccessControlCreateWithFlags(nil, accessibility.attribute, .privateKeyUsage, &error)
            else {
                throw .keyGenerationFailed(P256Key.describe(error))
            }
            privateAttributes[kSecAttrAccessControl] = access
            attributes[kSecAttrTokenID] = kSecAttrTokenIDSecureEnclave
        } else {
            privateAttributes[kSecAttrAccessible] = accessibility.attribute
        }
        attributes[kSecPrivateKeyAttrs] = privateAttributes
        var error: Unmanaged<CFError>?
        guard let key = SecKeyCreateRandomKey(attributes as CFDictionary, &error) else {
            throw .keychain(status: P256Key.status(error), operation: secureEnclave ? "create Secure Enclave key" : "create key")
        }
        return key
    }

    private func wrap<T>(_ body: () throws(KeychainError) -> T) throws(IdentityStoreError) -> T {
        do {
            return try body()
        } catch {
            throw .keychain(status: error.status, operation: error.operation)
        }
    }
}

extension P256Key {
    static func isInSecureEnclave(_ key: SecKey) -> Bool {
        guard let attributes = SecKeyCopyAttributes(key) as? [CFString: Any],
            let token = attributes[kSecAttrTokenID] as? String
        else { return false }
        return token == kSecAttrTokenIDSecureEnclave as String
    }

    /// A software private key's bytes (X9.63: `04 ‖ X ‖ Y ‖ K`). Fails for a Secure Enclave key.
    static func exportPrivate(_ key: SecKey) throws(IdentityStoreError) -> Data {
        var error: Unmanaged<CFError>?
        guard let data = SecKeyCopyExternalRepresentation(key, &error) as Data? else {
            throw .keyGenerationFailed(describe(error))
        }
        return data
    }

    static func importPrivate(_ data: Data) throws(IdentityStoreError) -> SecKey {
        let attributes: [CFString: Any] = [
            kSecAttrKeyType: kSecAttrKeyTypeECSECPrimeRandom,
            kSecAttrKeyClass: kSecAttrKeyClassPrivate,
            kSecAttrKeySizeInBits: 256,
        ]
        var error: Unmanaged<CFError>?
        guard let key = SecKeyCreateWithData(data as CFData, attributes as CFDictionary, &error) else {
            throw .inconsistent("the stored key is unreadable: \(describe(error))")
        }
        return key
    }
}
