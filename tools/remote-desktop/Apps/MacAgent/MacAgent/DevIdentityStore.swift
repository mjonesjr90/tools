import Foundation

/// M1-only TLS identity for the agent (M1-DESIGN §3.4): a self-signed RSA-2048 PKCS#12 made once with the
/// system `openssl` and kept in Application Support (directory mode 0700). M3 replaces this with a
/// keychain-backed identity generated in-process.
struct DevIdentityStore {
    /// Protects only the file at rest next to its own key; the directory permissions are the real protection.
    static let passphrase = "rd-dev-identity"

    var directory: URL = URL.applicationSupportDirectory.appending(path: "RemoteDesktopAgent", directoryHint: .isDirectory)

    var identityURL: URL { directory.appending(path: "dev-identity.p12") }

    enum Failure: Error, CustomStringConvertible {
        case openssl(step: String, status: Int32, output: String)

        var description: String {
            switch self {
            case let .openssl(step, status, output):
                "openssl \(step) failed (\(status)): \(output)"
            }
        }
    }

    /// Returns the PKCS#12 bytes, creating the identity on first use.
    func loadOrCreate() async throws -> Data {
        if let data = try? Data(contentsOf: identityURL) { return data }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        let scratch = FileManager.default.temporaryDirectory.appending(path: "rd-identity-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: scratch) }
        let key = scratch.appending(path: "key.pem").path
        let cert = scratch.appending(path: "cert.pem").path
        let p12 = scratch.appending(path: "identity.p12").path

        let host = ProcessInfo.processInfo.hostName
        try await Self.openssl("req", ["req", "-x509", "-newkey", "rsa:2048", "-nodes", "-days", "3650",
                                       "-subj", "/CN=RemoteDesktop Agent (\(host))",
                                       "-keyout", key, "-out", cert])
        try await Self.openssl("pkcs12", ["pkcs12", "-export", "-inkey", key, "-in", cert, "-out", p12,
                                          "-passout", "pass:\(Self.passphrase)"])
        let data = try Data(contentsOf: URL(filePath: p12))
        try data.write(to: identityURL, options: [.atomic])
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: identityURL.path)
        return data
    }

    private static func openssl(_ step: String, _ arguments: [String]) async throws {
        let process = Process()
        process.executableURL = URL(filePath: "/usr/bin/openssl")
        process.arguments = arguments
        let output = Pipe()
        process.standardOutput = output
        process.standardError = output
        let status: Int32 = try await withCheckedThrowingContinuation { continuation in
            process.terminationHandler = { continuation.resume(returning: $0.terminationStatus) }
            do { try process.run() } catch { continuation.resume(throwing: error) }
        }
        guard status == 0 else {
            let text = String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
            throw Failure.openssl(step: step, status: status, output: text)
        }
    }
}
