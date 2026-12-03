import Foundation
import Synchronization

public enum PairedStoreError: Error, Equatable {
    /// A Keychain call failed. `operation` names the call, never the data.
    case keychain(status: Int32, operation: String)
    case file(String)
    /// The stored data exists but cannot be read as what it should be.
    case corrupt(String)
}

/// The agent's list of devices that may connect.
public protocol PairedDeviceStore: Sendable {
    func load() throws -> [PairedDevice]
    /// Inserts the device, or replaces the one with the same fingerprint.
    func save(_ device: PairedDevice) throws
    /// Removing a fingerprint that is not stored is not an error.
    func remove(_ fingerprint: CertificateFingerprint) throws
}

/// The client's list of Macs it has paired with.
public protocol PairedHostStore: Sendable {
    func load() throws -> [PairedHost]
    /// Inserts the host, or replaces the one with the same `id`.
    func save(_ host: PairedHost) throws
    /// Removing an ID that is not stored is not an error.
    func remove(_ id: String) throws
}

// MARK: - In memory

/// For tests and previews. Keeps insertion order.
public final class InMemoryPairedDeviceStore: PairedDeviceStore {
    private let devices: Mutex<[PairedDevice]>

    public init(_ devices: [PairedDevice] = []) {
        self.devices = Mutex(devices)
    }

    public func load() -> [PairedDevice] { devices.withLock { $0 } }

    public func save(_ device: PairedDevice) {
        devices.withLock { devices in
            if let index = devices.firstIndex(where: { $0.fingerprint == device.fingerprint }) {
                devices[index] = device
            } else {
                devices.append(device)
            }
        }
    }

    public func remove(_ fingerprint: CertificateFingerprint) {
        devices.withLock { $0.removeAll { $0.fingerprint == fingerprint } }
    }
}

/// For tests and previews. Keeps insertion order.
public final class InMemoryPairedHostStore: PairedHostStore {
    private let hosts: Mutex<[PairedHost]>

    public init(_ hosts: [PairedHost] = []) {
        self.hosts = Mutex(hosts)
    }

    public func load() -> [PairedHost] { hosts.withLock { $0 } }

    public func save(_ host: PairedHost) {
        hosts.withLock { hosts in
            if let index = hosts.firstIndex(where: { $0.id == host.id }) {
                hosts[index] = host
            } else {
                hosts.append(host)
            }
        }
    }

    public func remove(_ id: String) {
        hosts.withLock { $0.removeAll { $0.id == id } }
    }
}

// MARK: - File (iOS paired hosts)

/// Paired hosts as one JSON file, for the iOS app (`Application Support/hosts.json`).
///
/// The file is written atomically, excluded from backups (the key these entries need does not
/// restore, so restored entries would all be dead) and readable after the first unlock.
/// A missing file is an empty list.
public final class FilePairedHostStore: PairedHostStore {
    private struct Document: Codable {
        var version = 1
        var hosts: [PairedHost]
    }

    public let url: URL
    private let lock = Mutex<Void>(())

    public init(url: URL) {
        self.url = url
    }

    public func load() throws -> [PairedHost] {
        try lock.withLock { _ in try read() }
    }

    public func save(_ host: PairedHost) throws {
        try lock.withLock { _ in
            var hosts = try read()
            if let index = hosts.firstIndex(where: { $0.id == host.id }) {
                hosts[index] = host
            } else {
                hosts.append(host)
            }
            try write(hosts)
        }
    }

    public func remove(_ id: String) throws {
        try lock.withLock { _ in
            var hosts = try read()
            let count = hosts.count
            hosts.removeAll { $0.id == id }
            if hosts.count != count { try write(hosts) }
        }
    }

    private func read() throws -> [PairedHost] {
        let data: Data
        do {
            data = try Data(contentsOf: url)
        } catch CocoaError.fileReadNoSuchFile, CocoaError.fileNoSuchFile {
            return []
        } catch {
            throw PairedStoreError.file(error.localizedDescription)
        }
        do {
            return try JSONDecoder().decode(Document.self, from: data).hosts
        } catch {
            throw PairedStoreError.corrupt("hosts file: \(error)")
        }
    }

    private func write(_ hosts: [PairedHost]) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        do {
            let data = try encoder.encode(Document(hosts: hosts))
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try data.write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
            var values = URLResourceValues()
            values.isExcludedFromBackup = true
            var target = url
            try target.setResourceValues(values)
        } catch {
            throw PairedStoreError.file(error.localizedDescription)
        }
    }
}

// MARK: - Keychain (Mac paired devices)

/// The agent's paired devices in the Keychain: one generic-password item per device, account =
/// fingerprint in hex, value = the `PairedDevice` as JSON.
///
/// This list is the authorization database, which is why it is not a plain file: any process
/// running as the user could add a fingerprint to a file.
public struct KeychainPairedDeviceStore: PairedDeviceStore {
    private let items: KeychainItems

    /// - Parameters:
    ///   - service: e.g. `"com.malcomjones.remotedesktop.agent.paired"`.
    ///   - dataProtectionKeychain: The same choice as for the identity (`KeychainIdentityStore`).
    public init(
        service: String, dataProtectionKeychain: Bool, accessibility: KeyAccessibility = .afterFirstUnlockThisDeviceOnly
    ) {
        items = KeychainItems(service: service, dataProtection: dataProtectionKeychain, accessibility: accessibility)
    }

    /// Oldest pairing first. An item that does not decode, or whose account is not the
    /// fingerprint inside it, is left out: that device is simply not paired.
    public func load() throws -> [PairedDevice] {
        let all = try wrap { () throws(KeychainError) in try items.readAll() }
        return all.compactMap { account, data -> PairedDevice? in
            guard let device = try? JSONDecoder().decode(PairedDevice.self, from: data),
                device.fingerprint.hex == account
            else { return nil }
            return device
        }.sorted { ($0.pairedAt, $0.fingerprint.hex) < ($1.pairedAt, $1.fingerprint.hex) }
    }

    public func save(_ device: PairedDevice) throws {
        let data: Data
        do {
            data = try JSONEncoder().encode(device)
        } catch {
            throw PairedStoreError.corrupt(String(describing: error))
        }
        try wrap { () throws(KeychainError) in try items.write(data, account: device.fingerprint.hex) }
    }

    public func remove(_ fingerprint: CertificateFingerprint) throws {
        try wrap { () throws(KeychainError) in try items.delete(account: fingerprint.hex) }
    }

    private func wrap<T>(_ body: () throws(KeychainError) -> T) throws(PairedStoreError) -> T {
        do {
            return try body()
        } catch {
            throw .keychain(status: error.status, operation: error.operation)
        }
    }
}
