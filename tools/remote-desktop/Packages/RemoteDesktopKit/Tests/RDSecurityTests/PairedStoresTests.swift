import Foundation
import Testing
@testable import RDSecurity

enum PairedSamples {
    static func fingerprint(_ seed: UInt8) -> CertificateFingerprint {
        CertificateFingerprint(bytes: Array(repeating: seed, count: 32))!
    }

    static func device(_ seed: UInt8, name: String = "Test iPhone", pairedAt: TimeInterval = 1_000) -> PairedDevice {
        PairedDevice(
            fingerprint: fingerprint(seed), name: name, model: "iPhone18,1",
            pairedAt: Date(timeIntervalSinceReferenceDate: pairedAt), tailscaleNodeID: "nTESTNODE\(seed)",
            tailscaleNodeName: "test-phone")
    }

    static func host(_ id: String, name: String = "Test Mac") -> PairedHost {
        PairedHost(
            id: id, name: name, addresses: ["100.101.102.103", "test-mac.example.ts.net"], port: 7300,
            fingerprint: fingerprint(9), pairedAt: Date(timeIntervalSinceReferenceDate: 2_000))
    }
}

@Suite struct PairedRecordTests {
    @Test func deviceCodesItsFingerprintAsHex() throws {
        let device = PairedSamples.device(0xAB)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let json = String(decoding: try encoder.encode(device), as: UTF8.self)
        #expect(json.contains("\"fingerprint\":\"" + String(repeating: "ab", count: 32) + "\""))
        #expect(try JSONDecoder().decode(PairedDevice.self, from: Data(json.utf8)) == device)
        #expect(device.id == device.fingerprint)
    }

    @Test func hostRoundTrips() throws {
        var host = PairedSamples.host("agent-1")
        host.lastConnectedAt = Date(timeIntervalSinceReferenceDate: 3_000.5)
        host.needsPairing = true
        #expect(try JSONDecoder().decode(PairedHost.self, from: try JSONEncoder().encode(host)) == host)
    }
}

@Suite struct InMemoryStoreTests {
    @Test func devicesInsertReplaceAndRemoveByFingerprint() {
        let store = InMemoryPairedDeviceStore([PairedSamples.device(1)])
        store.save(PairedSamples.device(2))
        store.save(PairedSamples.device(1, name: "Renamed"))
        #expect(store.load().map(\.name) == ["Renamed", "Test iPhone"])
        store.remove(PairedSamples.fingerprint(1))
        store.remove(PairedSamples.fingerprint(7))
        #expect(store.load() == [PairedSamples.device(2)])
    }

    @Test func hostsInsertReplaceAndRemoveByID() {
        let store = InMemoryPairedHostStore()
        store.save(PairedSamples.host("a"))
        store.save(PairedSamples.host("b"))
        store.save(PairedSamples.host("a", name: "Renamed"))
        #expect(store.load().map(\.name) == ["Renamed", "Test Mac"])
        store.remove("a")
        store.remove("nothing")
        #expect(store.load() == [PairedSamples.host("b")])
    }
}

@Suite struct FilePairedHostStoreTests {
    static func temporaryURL() -> URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("rdkit-tests-\(UUID().uuidString)", isDirectory: true)
            .appendingPathComponent("nested/hosts.json")
    }

    @Test func aMissingFileIsAnEmptyList() throws {
        let store = FilePairedHostStore(url: Self.temporaryURL())
        #expect(try store.load().isEmpty)
        try store.remove("nothing")
        #expect(!FileManager.default.fileExists(atPath: store.url.path))
    }

    @Test func savesReplacesRemovesAndSurvivesANewInstance() throws {
        let url = Self.temporaryURL()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent().deletingLastPathComponent()) }
        let store = FilePairedHostStore(url: url)
        try store.save(PairedSamples.host("a"))
        try store.save(PairedSamples.host("b"))
        var changed = PairedSamples.host("a", name: "Renamed")
        changed.lastConnectedAt = Date(timeIntervalSinceReferenceDate: 12_345.678)
        changed.needsPairing = true
        try store.save(changed)

        let reopened = FilePairedHostStore(url: url)
        #expect(try reopened.load() == [changed, PairedSamples.host("b")])
        try reopened.remove("a")
        #expect(try store.load() == [PairedSamples.host("b")])

        #expect(try url.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup == true)
        // Readable text, with a version for later.
        let text = try String(contentsOf: url, encoding: .utf8)
        #expect(text.contains("\"version\" : 1"))
    }

    @Test func aCorruptFileIsAnErrorNotAnEmptyList() throws {
        let url = Self.temporaryURL()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent().deletingLastPathComponent()) }
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("not json".utf8).write(to: url)
        let store = FilePairedHostStore(url: url)
        #expect(throws: PairedStoreError.self) { try store.load() }
        // And it is not overwritten by a save.
        #expect(throws: PairedStoreError.self) { try store.save(PairedSamples.host("a")) }
        #expect(try Data(contentsOf: url) == Data("not json".utf8))
    }
}

@Suite(.enabled(if: keychainTestsEnabled), .serialized) struct KeychainPairedDeviceStoreTests {
    static func roundTrip(dataProtection: Bool) throws {
        let service = "com.malcomjones.remotedesktop.tests.\(UUID().uuidString)"
        let store = KeychainPairedDeviceStore(service: service, dataProtectionKeychain: dataProtection)
        let devices = [PairedSamples.device(1, pairedAt: 100), PairedSamples.device(2, pairedAt: 50)]
        defer { for device in devices { try? store.remove(device.fingerprint) } }

        #expect(try store.load().isEmpty)
        for device in devices { try store.save(device) }
        // Oldest pairing first.
        #expect(try store.load() == [devices[1], devices[0]])

        var renamed = devices[0]
        renamed.name = "Renamed"
        renamed.lastConnectedAt = Date(timeIntervalSinceReferenceDate: 500)
        try store.save(renamed)
        #expect(try store.load() == [devices[1], renamed])

        try store.remove(devices[1].fingerprint)
        try store.remove(devices[1].fingerprint)
        #expect(try store.load() == [renamed])
        try store.remove(renamed.fingerprint)
        #expect(try store.load().isEmpty)
    }

    @Test func loginKeychainRoundTrip() throws {
        try Self.roundTrip(dataProtection: false)
    }

    @Test(.enabled(if: KeychainIdentityStore.isDataProtectionKeychainAvailable))
    func dataProtectionKeychainRoundTrip() throws {
        try Self.roundTrip(dataProtection: true)
    }
}
