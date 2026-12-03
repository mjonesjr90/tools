import Foundation
import RDSecurity
import RDSession

/// The agent's long-lived TLS identity: a Secure Enclave key in the data-protection Keychain (the
/// `keychain-access-groups` entitlement, owner decision M3 Q1), else a software key in the login keychain.
enum AgentIdentity {
    static let service = "com.malcomjones.remotedesktop.agent.identity"
    static let commonName = "rd-agent"

    static func store() -> KeychainIdentityStore {
        KeychainIdentityStore(service: service,
                              dataProtectionKeychain: KeychainIdentityStore.isDataProtectionKeychainAvailable,
                              accessibility: .afterFirstUnlockThisDeviceOnly)
    }

    static func load() throws(IdentityStoreError) -> DeviceIdentity {
        try store().loadOrCreate(commonName: commonName)
    }
}

#if DEBUG
/// Debug only: `-rd.identitySelfTest YES` loads (or creates) the agent identity, runs an in-process mutual-TLS
/// handshake with it and writes the report to `selftest.log`. M3 go/no-go A.
enum IdentitySelfTestRunner {
    static var isRequested: Bool { UserDefaults.standard.bool(forKey: "rd.identitySelfTest") }

    static func run() async {
        let log = SelfTestLog()
        log.write("identity dataProtectionKeychain=\(KeychainIdentityStore.isDataProtectionKeychainAvailable)")
        do {
            let identity = try AgentIdentity.load()
            let report = await IdentitySelfTest.run(identity)
            log.write("IDENTITY \(report.passed ? "PASS" : "FAIL") \(report.summary)")
        } catch {
            log.write("IDENTITY FAIL load: \(error)")
        }
    }
}
#endif
