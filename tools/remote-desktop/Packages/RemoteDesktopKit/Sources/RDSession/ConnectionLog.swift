import Foundation
import RDSecurity
import os

/// Everything the agent ever writes about connections (docs/M3-DESIGN.md §7.3).
///
/// The type is the policy: no case can carry a key press, typed text, clipboard data, a pairing
/// token or a pairing code. Fingerprints appear in their short form.
public enum ConnectionEvent: Sendable, Equatable, Codable {
    case listening(addresses: [String], port: UInt16)
    case notListening(reason: String)
    /// A connection that finished TLS and was turned away by admission.
    case refused(reason: RefusalReason, address: String?, fingerprint: String?)
    /// Connections that failed the TLS handshake (an unknown certificate, or none), in bulk.
    case refusedHandshakes(count: Int, lastAddress: String?)
    case pairingOpened
    case pairingClosed(reason: String)
    case paired(device: String, fingerprint: String, node: String?)
    case pairingFailed(reason: PairingFailure, address: String?)
    case sessionStarted(device: String, address: String?, node: String?)
    case sessionEnded(device: String, reason: String, seconds: Int)
    case revoked(device: String)
    case disconnectedAll
}

/// Keeps the newest connection events in memory, sends each to `os.Logger`, and appends them to
/// a small file (JSON lines, mode 0600, rotated once) when given a URL.
public actor ConnectionLog {
    public struct Entry: Sendable, Equatable, Codable {
        public var date: Date
        public var event: ConnectionEvent

        public init(date: Date, event: ConnectionEvent) {
            self.date = date
            self.event = event
        }
    }

    /// The newest entries, oldest first, at most `capacity`.
    public private(set) var recent: [Entry] = []
    /// The file being written, if any. The previous one is next to it with `.1` appended.
    public nonisolated let fileURL: URL?

    private let capacity: Int
    private let maxFileBytes: Int
    private let refusalInterval: Duration
    private let now: @Sendable () -> Date
    private let logger = Logger(subsystem: "com.malcomjones.remotedesktop", category: "connections")

    private var pendingRefusals = 0
    private var lastRefusedAddress: String?
    private var lastRefusalReport: ContinuousClock.Instant?
    private var refusalFlush: Task<Void, Never>?

    /// - Parameters:
    ///   - fileURL: Where to append. `nil` keeps the events in memory (and `os.Logger`) only.
    ///   - capacity: How many entries `recent` keeps.
    ///   - maxFileBytes: When the file passes this size it becomes `<name>.1` and a new one starts.
    ///   - refusalInterval: `noteRefusedHandshake` writes at most one line per interval.
    public init(
        fileURL: URL?, capacity: Int = 200, maxFileBytes: Int = 512 * 1024, refusalInterval: Duration = .seconds(60),
        now: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.fileURL = fileURL
        self.capacity = max(capacity, 1)
        self.maxFileBytes = max(maxFileBytes, 1024)
        self.refusalInterval = refusalInterval
        self.now = now
    }

    public func record(_ event: ConnectionEvent) {
        let entry = Entry(date: now(), event: event)
        recent.append(entry)
        if recent.count > capacity { recent.removeFirst(recent.count - capacity) }
        let line = Self.line(for: entry)
        // Nothing in an event is private (see the type), and the log is only useful if it can be read.
        logger.notice("\(Self.text(for: event), privacy: .public)")
        if let fileURL, let line { append(line, to: fileURL) }
    }

    /// Counts a connection that failed its TLS handshake (from `TransportListener.refusedHandshakes`).
    /// The first is logged at once; after that at most one `refusedHandshakes` line per interval
    /// carries the count, so a peer that hammers the port cannot fill the log.
    public func noteRefusedHandshake(address: String?) {
        pendingRefusals += 1
        lastRefusedAddress = address
        guard refusalFlush == nil else { return }
        let clock = ContinuousClock()
        if let last = lastRefusalReport, clock.now - last < refusalInterval {
            let wait = refusalInterval - (clock.now - last)
            refusalFlush = Task { [weak self] in
                try? await Task.sleep(for: wait)
                await self?.flushRefusals()
            }
        } else {
            flushRefusals()
        }
    }

    private func flushRefusals() {
        refusalFlush = nil
        guard pendingRefusals > 0 else { return }
        lastRefusalReport = ContinuousClock.now
        record(.refusedHandshakes(count: pendingRefusals, lastAddress: lastRefusedAddress))
        pendingRefusals = 0
        lastRefusedAddress = nil
    }

    // MARK: Encoding

    private static func encoder() -> JSONEncoder {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        encoder.dateEncodingStrategy = .iso8601
        return encoder
    }

    static func line(for entry: Entry) -> Data? {
        guard var data = try? encoder().encode(entry) else { return nil }
        data.append(UInt8(ascii: "\n"))
        return data
    }

    static func text(for event: ConnectionEvent) -> String {
        (try? encoder().encode(event)).map { String(decoding: $0, as: UTF8.self) } ?? "unencodable event"
    }

    /// Reads a log file back. Lines that do not decode (a newer build's events) are skipped.
    public static func entries(in data: Data) -> [Entry] {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return data.split(separator: UInt8(ascii: "\n")).compactMap { try? decoder.decode(Entry.self, from: Data($0)) }
    }

    // MARK: File

    private func append(_ line: Data, to url: URL) {
        let manager = FileManager.default
        let path = url.path
        if let size = (try? manager.attributesOfItem(atPath: path))?[.size] as? Int, size + line.count > maxFileBytes {
            let previous = url.appendingPathExtension("1")
            try? manager.removeItem(at: previous)
            try? manager.moveItem(at: url, to: previous)
        }
        if !manager.fileExists(atPath: path) {
            try? manager.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            // Created empty and private, then appended to: the mode is right from the first byte.
            guard manager.createFile(atPath: path, contents: nil, attributes: [.posixPermissions: 0o600]) else { return }
        }
        guard let handle = try? FileHandle(forWritingTo: url) else { return }
        defer { try? handle.close() }
        _ = try? handle.seekToEnd()
        try? handle.write(contentsOf: line)
    }
}
