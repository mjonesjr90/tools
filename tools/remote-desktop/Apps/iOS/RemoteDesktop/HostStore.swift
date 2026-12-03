import Foundation
import Observation
import OSLog
import RDSecurity
import RDSession
import UIKit

/// This device's identity and its paired Macs (M3-DESIGN §6, §7.2). The list lives in
/// `Application Support/hosts.json`, excluded from backup (the Keychain key doesn't restore, so restored
/// entries would all be dead).
@MainActor @Observable
final class HostStore {
    private(set) var hosts: [PairedHost] = []
    /// Set when the identity or the list can't be loaded; the hosts screen shows it.
    private(set) var loadError: String?
    private(set) var identity: DeviceIdentity?

    @ObservationIgnored private let store: (any PairedHostStore)?
    @ObservationIgnored private let log = Logger(subsystem: "com.malcomjones.remotedesktop", category: "pairing")

    init() {
        let url = URL.applicationSupportDirectory.appending(path: "hosts.json")
        let store = FilePairedHostStore(url: url)
        self.store = store
        do {
            identity = try ClientIdentity.load()
        } catch {
            loadError = "This device's key couldn't be loaded: \(error)"
        }
        do {
            hosts = try store.load()
            Self.excludeFromBackup(url)
        } catch {
            // Don't wipe a corrupt list silently.
            loadError = "The list of paired Macs couldn't be read: \(error)"
        }
    }

    /// For previews.
    init(previewHosts: [PairedHost]) {
        store = nil
        hosts = previewHosts
    }

    /// Pairs with the Mac in the code and saves it. Returns nil on success, else a message to show.
    func pair(_ payload: PairingPayload) async -> String? {
        guard let identity else { return loadError ?? "This device has no key." }
        let device = UIDevice.current
        let info = DeviceInfo(
            name: device.name, model: device.model,
            appVersion: Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0")
        do {
            let host = try await PairingClient.pair(with: payload, identity: identity.tls, device: info)
            try save(host)
            log.notice("paired with \(host.name, privacy: .public) \(host.fingerprint.shortDescription, privacy: .public)")
            return nil
        } catch let error as PairingError {
            log.notice("pairing failed: \(String(describing: error), privacy: .public)")
            return Self.message(for: error)
        } catch {
            return "Paired, but the Mac couldn't be saved: \(error)"
        }
    }

    func forget(_ host: PairedHost) {
        do {
            try store?.remove(host.id)
            hosts.removeAll { $0.id == host.id }
        } catch {
            loadError = "Couldn't forget \(host.name): \(error)"
        }
    }

    func markNeedsPairing(_ id: String) {
        update(id) { $0.needsPairing = true }
    }

    func noteConnected(_ id: String) {
        update(id) {
            $0.lastConnectedAt = .now
            $0.needsPairing = false
        }
    }

    private func update(_ id: String, _ change: (inout PairedHost) -> Void) {
        guard var host = hosts.first(where: { $0.id == id }) else { return }
        change(&host)
        try? save(host)
    }

    private func save(_ host: PairedHost) throws {
        try store?.save(host)
        if let index = hosts.firstIndex(where: { $0.id == host.id }) {
            hosts[index] = host
        } else {
            hosts.append(host)
        }
        Self.excludeFromBackup(URL.applicationSupportDirectory.appending(path: "hosts.json"))
    }

    private static func excludeFromBackup(_ url: URL) {
        var url = url
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? url.setResourceValues(values)
    }

    static func message(for error: PairingError) -> String {
        switch error {
        case .unreachable: "Can't reach the Mac. Is Tailscale on, on this device and on the Mac?"
        case .agentIdentityMismatch: "The Mac that answered is not the Mac in the code."
        case .refused(.notPairing), .refused(.expired):
            "The code expired or was already used. Choose New Code on the Mac and scan again."
        case .refused(.badToken): "The Mac didn't accept this code. Choose New Code on the Mac and scan again."
        case .refused(.tooManyAttempts): "Too many tries. Choose New Code on the Mac."
        case .refused(.full): "The Mac already has 16 paired devices. Revoke one in its menu, then try again."
        case .refused(.denied): "The Mac refused to pair."
        case .refused(let other): "The Mac refused to pair (\(other.rawValue))."
        case .timedOut: "The Mac didn't answer in time."
        case .protocolError(let message): "Something went wrong while pairing: \(message)"
        }
    }
}
