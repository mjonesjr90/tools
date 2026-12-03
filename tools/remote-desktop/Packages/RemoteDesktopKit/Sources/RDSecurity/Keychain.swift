import Foundation
import Security

/// When a Keychain item can be read. Both choices keep the item on this device: it does not sync
/// and does not restore to another device.
public enum KeyAccessibility: String, Sendable, Codable {
    /// Only while the device is unlocked. For the phone, which connects in the foreground.
    case whenUnlockedThisDeviceOnly
    /// From the first unlock after a restart. For the Mac, which must answer while its screen is locked.
    case afterFirstUnlockThisDeviceOnly

    var attribute: CFString {
        switch self {
        case .whenUnlockedThisDeviceOnly: kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        case .afterFirstUnlockThisDeviceOnly: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        }
    }
}

/// A failed Keychain call: which one, and the `OSStatus`. Never carries item data.
struct KeychainError: Error, Equatable {
    var status: Int32
    var operation: String
}

/// Generic-password items of one service, in one of the two keychains.
///
/// - `dataProtection == true`: the data-protection Keychain (the only one on iOS; on the Mac it
///   needs the `keychain-access-groups` entitlement). Items carry `accessibility`.
/// - `dataProtection == false`: the Mac's login keychain. Items are guarded by its access list
///   (the creating app's code signature); `accessibility` does not apply there.
struct KeychainItems: Sendable {
    var service: String
    var dataProtection: Bool
    var accessibility: KeyAccessibility

    private func base(account: String?) -> [CFString: Any] {
        var query: [CFString: Any] = [
            kSecClass: kSecClassGenericPassword,
            kSecAttrService: service,
        ]
        if let account { query[kSecAttrAccount] = account }
        if dataProtection { query[kSecUseDataProtectionKeychain] = true }
        return query
    }

    /// The item's data, or `nil` if there is no such item.
    func read(account: String) throws(KeychainError) -> Data? {
        var query = base(account: account)
        query[kSecReturnData] = true
        query[kSecMatchLimit] = kSecMatchLimitOne
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess, let data = result as? Data else {
            throw KeychainError(status: status, operation: "read item")
        }
        return data
    }

    /// Inserts the item or replaces its data.
    func write(_ data: Data, account: String) throws(KeychainError) {
        var attributes = base(account: account)
        attributes[kSecValueData] = data
        if dataProtection { attributes[kSecAttrAccessible] = accessibility.attribute }
        var status = SecItemAdd(attributes as CFDictionary, nil)
        if status == errSecDuplicateItem {
            status = SecItemUpdate(base(account: account) as CFDictionary, [kSecValueData: data] as CFDictionary)
        }
        guard status == errSecSuccess else { throw KeychainError(status: status, operation: "write item") }
    }

    /// Removes the item. Not finding it is not an error.
    func delete(account: String) throws(KeychainError) {
        let status = SecItemDelete(base(account: account) as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else {
            throw KeychainError(status: status, operation: "delete item")
        }
    }

    /// Every item of the service, by account.
    func readAll() throws(KeychainError) -> [String: Data] {
        var query = base(account: nil)
        query[kSecMatchLimit] = kSecMatchLimitAll
        query[kSecReturnAttributes] = true
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        if status == errSecItemNotFound { return [:] }
        guard status == errSecSuccess, let items = result as? [[CFString: Any]] else {
            throw KeychainError(status: status, operation: "list items")
        }
        // The login keychain refuses "all matches" together with "return data", so read one by one.
        var all: [String: Data] = [:]
        for item in items {
            guard let account = item[kSecAttrAccount] as? String else { continue }
            if let data = try read(account: account) { all[account] = data }
        }
        return all
    }

    /// Whether this process may use the data-protection Keychain at all. Always true on iOS; on
    /// the Mac it is false without the `keychain-access-groups` entitlement (`errSecMissingEntitlement`).
    ///
    /// Only a write shows the difference (a lookup answers "not found" either way, verified), so
    /// this adds an empty marker item and removes it again.
    static var isDataProtectionAvailable: Bool {
        let item: [CFString: Any] = [
            kSecClass: kSecClassGenericPassword,
            kSecAttrService: "com.malcomjones.remotedesktop.probe",
            kSecAttrAccount: "probe",
            kSecUseDataProtectionKeychain: true,
        ]
        var attributes = item
        attributes[kSecValueData] = Data()
        attributes[kSecAttrAccessible] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        let status = SecItemAdd(attributes as CFDictionary, nil)
        guard status == errSecSuccess || status == errSecDuplicateItem else { return false }
        SecItemDelete(item as CFDictionary)
        return true
    }
}
