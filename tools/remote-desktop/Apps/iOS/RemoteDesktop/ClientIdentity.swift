import Foundation
import RDSecurity
import RDSession

/// This device's long-lived TLS identity: a Secure Enclave key in the app's default Keychain access group
/// (a software key on the Simulator). Loaded once at launch.
enum ClientIdentity {
    static let service = "com.malcomjones.remotedesktop.identity"
    static let commonName = "rd-client"

    static func store() -> KeychainIdentityStore {
        KeychainIdentityStore(service: service, dataProtectionKeychain: true,
                              accessibility: .whenUnlockedThisDeviceOnly)
    }

    static func load() throws(IdentityStoreError) -> DeviceIdentity {
        try store().loadOrCreate(commonName: commonName)
    }
}
