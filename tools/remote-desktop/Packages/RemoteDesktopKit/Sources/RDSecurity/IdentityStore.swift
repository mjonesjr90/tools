import Foundation
import Security
import Synchronization

/// Where a device's private key is kept.
public enum KeyProtection: String, Sendable, Codable {
    /// In the Secure Enclave: usable for signing, impossible to copy out.
    case secureEnclave
    /// A software key in the Keychain (or, for `EphemeralIdentityStore`, in memory).
    case software
}

/// This install's TLS identity and how well its key is protected.
public struct DeviceIdentity: Sendable {
    public let tls: TLSIdentity
    public let protection: KeyProtection

    public init(tls: TLSIdentity, protection: KeyProtection) {
        self.tls = tls
        self.protection = protection
    }

    /// What the peer pins: SHA-256 of the certificate.
    public var fingerprint: CertificateFingerprint { tls.certificateFingerprint }
}

public enum IdentityStoreError: Error, Equatable {
    /// A Keychain call failed. `operation` names the call, never the data.
    case keychain(status: Int32, operation: String)
    case keyGenerationFailed(String)
    case certificate(CertificateFactoryError)
    case identity(TLSIdentityError)
    /// A key was found without its certificate or the other way round, and could not be repaired.
    case inconsistent(String)
}

public protocol IdentityStore: Sendable {
    /// Loads the identity, creating key and certificate on first use.
    func loadOrCreate(commonName: String) throws(IdentityStoreError) -> DeviceIdentity
    /// Deletes key and certificate. Every pairing made with them is dead afterwards.
    func delete() throws(IdentityStoreError)
}

/// A software key held in memory. For tests, the self-tests and the loopback viewer.
///
/// Copies of one store share the identity; a new `EphemeralIdentityStore()` is a new identity.
public struct EphemeralIdentityStore: IdentityStore {
    private final class Box: Sendable {
        let identity = Mutex<DeviceIdentity?>(nil)
    }

    private let box = Box()

    public init() {}

    public func loadOrCreate(commonName: String) throws(IdentityStoreError) -> DeviceIdentity {
        if let existing = box.identity.withLock({ $0 }) { return existing }
        let made = try Self.make(commonName: commonName)
        return box.identity.withLock { stored in
            if let stored { return stored }
            stored = made
            return made
        }
    }

    public func delete() throws(IdentityStoreError) {
        box.identity.withLock { $0 = nil }
    }

    static func make(commonName: String) throws(IdentityStoreError) -> DeviceIdentity {
        let key = try P256Key.makeInMemory()
        return try DeviceIdentity.make(commonName: commonName, key: key, protection: .software).identity
    }
}

extension DeviceIdentity {
    /// Signs a new certificate with `key` and pairs the two.
    static func make(
        commonName: String, key: SecKey, protection: KeyProtection
    ) throws(IdentityStoreError) -> (identity: DeviceIdentity, certificateDER: Data) {
        let der: Data
        do {
            der = try CertificateFactory.selfSigned(commonName: commonName, key: key)
        } catch {
            throw .certificate(error)
        }
        return (try assemble(certificateDER: der, key: key, protection: protection), der)
    }

    static func assemble(
        certificateDER: Data, key: SecKey, protection: KeyProtection
    ) throws(IdentityStoreError) -> DeviceIdentity {
        do {
            return DeviceIdentity(tls: try TLSIdentity.make(certificateDER: certificateDER, privateKey: key), protection: protection)
        } catch {
            throw .identity(error)
        }
    }
}
