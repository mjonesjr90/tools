import Foundation
import RDSecurity
import Testing
@testable import RDSession

@Suite struct ConnectionLogTests {
    static let all: [ConnectionEvent] = [
        .listening(addresses: ["100.64.0.1", "fd7a:115c:a1e0::1"], port: 7300),
        .notListening(reason: "waiting for Tailscale"),
        .refused(reason: .whoisDifferentUser, address: "100.64.0.9", fingerprint: "A1B2 C3D4 E5F6 0718"),
        .refused(reason: .noCertificate, address: nil, fingerprint: nil),
        .refusedHandshakes(count: 12, lastAddress: "100.64.0.9"),
        .pairingOpened,
        .pairingClosed(reason: "expired"),
        .paired(device: "Test iPhone", fingerprint: "A1B2 C3D4 E5F6 0718", node: "test-phone"),
        .pairingFailed(reason: .tooManyAttempts, address: "100.64.0.9"),
        .sessionStarted(device: "Test iPhone", address: "100.64.0.2", node: nil),
        .sessionEnded(device: "Test iPhone", reason: "peerSaidBye(stopped)", seconds: 95),
        .revoked(device: "Test iPhone"),
        .disconnectedAll,
    ]

    static func temporaryURL() -> URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("rdkit-log-tests-\(UUID().uuidString)", isDirectory: true)
            .appendingPathComponent("connections.log")
    }

    @Test func keepsOnlyTheNewestEntries() async {
        let log = ConnectionLog(fileURL: nil, capacity: 3)
        for index in 0..<5 { await log.record(.revoked(device: "device \(index)")) }
        #expect(await log.recent.map(\.event) == (2..<5).map { .revoked(device: "device \($0)") })
        #expect(log.fileURL == nil)
    }

    @Test func writesPrivateJSONLinesThatDecodeBack() async throws {
        let url = Self.temporaryURL()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let date = Date(timeIntervalSince1970: 1_800_000_000)
        let log = ConnectionLog(fileURL: url, now: { date })
        for event in Self.all { await log.record(event) }

        let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
        #expect((attributes[.posixPermissions] as? NSNumber)?.intValue == 0o600)

        let data = try Data(contentsOf: url)
        let lines = String(decoding: data, as: UTF8.self).split(separator: "\n")
        #expect(lines.count == Self.all.count)
        #expect(lines[5] == #"{"date":"2027-01-15T08:00:00Z","event":{"pairingOpened":{}}}"#)
        #expect(
            lines[2]
                == #"{"date":"2027-01-15T08:00:00Z","event":{"refused":{"address":"100.64.0.9","fingerprint":"A1B2 C3D4 E5F6 0718","reason":"whoisDifferentUser"}}}"#
        )
        let entries = ConnectionLog.entries(in: data)
        #expect(entries.map(\.event) == Self.all)
        #expect(entries.allSatisfy { $0.date == date })
        #expect(await log.recent == entries)
    }

    @Test func rotatesOnceWhenTheFileIsFull() async throws {
        let url = Self.temporaryURL()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let log = ConnectionLog(fileURL: url, maxFileBytes: 2048)
        for index in 0..<100 { await log.record(.revoked(device: "device number \(index)")) }

        let current = try Data(contentsOf: url)
        let previous = try Data(contentsOf: url.appendingPathExtension("1"))
        #expect(current.count <= 2048 && previous.count <= 2048)
        #expect(!current.isEmpty && !previous.isEmpty)
        // The newest entry is in the current file, and the two files follow on from each other.
        let newest = ConnectionLog.entries(in: current)
        let older = ConnectionLog.entries(in: previous)
        #expect(newest.last?.event == .revoked(device: "device number 99"))
        #expect((older + newest).map(\.event) == ((100 - older.count - newest.count)..<100).map { .revoked(device: "device number \($0)") })
        // Only one old file is kept, and both are private.
        let files = try FileManager.default.contentsOfDirectory(atPath: url.deletingLastPathComponent().path)
        #expect(files.sorted() == ["connections.log", "connections.log.1"])
        for file in [url, url.appendingPathExtension("1")] {
            let mode = try FileManager.default.attributesOfItem(atPath: file.path)[.posixPermissions] as? NSNumber
            #expect(mode?.intValue == 0o600)
        }
    }

    @Test func refusedHandshakesAreSummarised() async throws {
        let log = ConnectionLog(fileURL: nil, refusalInterval: .milliseconds(150))
        // The first is reported at once; the flood behind it becomes one line when the interval is over.
        await log.noteRefusedHandshake(address: "100.64.0.9")
        #expect(await log.recent.map(\.event) == [.refusedHandshakes(count: 1, lastAddress: "100.64.0.9")])
        for index in 0..<50 { await log.noteRefusedHandshake(address: "100.64.0.\(index)") }
        #expect(await log.recent.count == 1)
        try await eventually { await log.recent.count == 2 }
        #expect(await log.recent.last?.event == .refusedHandshakes(count: 50, lastAddress: "100.64.0.49"))
        // Quiet afterwards: nothing more is written.
        try await Task.sleep(for: .milliseconds(250))
        #expect(await log.recent.count == 2)
    }

    @Test func aLineFromANewerBuildIsSkipped() {
        let data = Data(
            """
            {"date":"2027-01-15T08:00:00Z","event":{"somethingNew":{"x":1}}}
            {"date":"2027-01-15T08:00:01Z","event":{"disconnectedAll":{}}}
            not json at all

            """.utf8)
        #expect(ConnectionLog.entries(in: data).map(\.event) == [.disconnectedAll])
    }

    @Test func anUnwritableFileDoesNotStopTheLog() async {
        let log = ConnectionLog(fileURL: URL(fileURLWithPath: "/nonexistent-volume/rdkit/connections.log"))
        await log.record(.disconnectedAll)
        #expect(await log.recent.map(\.event) == [.disconnectedAll])
    }
}
