#if os(macOS)
import Foundation
import Synchronization

/// Asks Tailscale through its command-line tool (docs/M3-DESIGN.md §5.3):
/// `tailscale whois --json <address>` and `tailscale status --json`.
///
/// The agent is not sandboxed, so it may start the tool. Each call is bounded by `timeout`, and
/// answers are cached for `cacheLifetime` so a burst of connections starts one process, not many.
public struct TailscaleCLI: TailscaleWhois {
    /// Where the tool is looked for, in order: inside the Tailscale app, then the usual wrappers.
    public static let defaultLocations = [
        "/Applications/Tailscale.app/Contents/MacOS/Tailscale",
        "/usr/local/bin/tailscale",
        "/opt/homebrew/bin/tailscale",
    ]

    private struct Cached<Value: Sendable>: Sendable {
        var value: Value
        var expires: ContinuousClock.Instant
    }

    private final class Cache: Sendable {
        let whois = Mutex<[String: Cached<WhoisResult>]>([:])
        let status = Mutex<Cached<TailscaleSelf>?>(nil)
    }

    /// The tool that will be run, or `nil` if none was found.
    public let executable: URL?
    private let timeout: Duration
    private let cacheLifetime: Duration
    private let cache = Cache()

    /// - Parameter executable: The tool to run. `nil` picks the first of `defaultLocations` that exists.
    public init(executable: URL? = nil, timeout: Duration = .seconds(2), cacheLifetime: Duration = .seconds(60)) {
        self.executable =
            executable
            ?? Self.defaultLocations.first { FileManager.default.isExecutableFile(atPath: $0) }.map(URL.init(fileURLWithPath:))
        self.timeout = timeout
        self.cacheLifetime = cacheLifetime
    }

    public func whois(address: String) async -> WhoisResult {
        // Only an IP literal is ever passed to the tool.
        guard Self.isIPLiteral(address) else { return .unavailable("not an IP address") }
        let now = ContinuousClock.now
        if let hit = cache.whois.withLock({ $0[address] }), hit.expires > now { return hit.value }

        let result: WhoisResult
        switch await run(["whois", "--json", address]) {
        case .failure(let reason):
            result = .unavailable(reason)
        case .success(let output):
            if output.status == 0 {
                result = (try? TailscaleJSON.parseWhois(output.stdout)).map(WhoisResult.peer) ?? .unavailable("unexpected output")
            } else if String(decoding: output.stderr + output.stdout, as: UTF8.self).contains("peer not found") {
                result = .notFound
            } else {
                result = .unavailable("exit \(output.status)")
            }
        }
        // A failure to ask is not remembered: the next connection asks again.
        if case .unavailable = result { return result }
        cache.whois.withLock { entries in
            entries = entries.filter { $0.value.expires > now }
            entries[address] = Cached(value: result, expires: now + cacheLifetime)
        }
        return result
    }

    public func status() async -> TailscaleSelf? {
        let now = ContinuousClock.now
        if let hit = cache.status.withLock({ $0 }), hit.expires > now { return hit.value }
        guard case .success(let output) = await run(["status", "--json"]), output.status == 0,
            let own = try? TailscaleJSON.parseStatus(output.stdout)
        else { return nil }
        cache.status.withLock { $0 = Cached(value: own, expires: now + cacheLifetime) }
        return own
    }

    /// How this Mac reaches the peer at `address` right now: one `tailscale status --json`, never
    /// cached, because the path changes while a session runs. `nil` if it cannot be told.
    public func path(of address: String) async -> TailscalePath? {
        guard Self.isIPLiteral(address), case .success(let output) = await run(["status", "--json"]), output.status == 0 else {
            return nil
        }
        return try? TailscaleJSON.parsePath(output.stdout, peerAddress: address)
    }

    static func isIPLiteral(_ text: String) -> Bool {
        var v4 = in_addr()
        var v6 = in6_addr()
        guard !text.contains("%"), text.utf8.count <= 45 else { return false }
        return inet_pton(AF_INET, text, &v4) == 1 || inet_pton(AF_INET6, text, &v6) == 1
    }

    // MARK: Running the tool

    private struct Output: Sendable {
        var status: Int32
        var stdout: Data
        var stderr: Data
    }

    private enum RunResult: Sendable {
        case success(Output)
        case failure(String)
    }

    private func run(_ arguments: [String]) async -> RunResult {
        guard let executable else { return .failure("the Tailscale command-line tool was not found") }
        let timeout = timeout
        return await withCheckedContinuation { continuation in
            let process = Process()
            process.executableURL = executable
            process.arguments = arguments
            process.standardInput = FileHandle.nullDevice
            let stdout = Pipe()
            let stderr = Pipe()
            process.standardOutput = stdout
            process.standardError = stderr

            // Whoever gets here first answers: the tool finishing, or the timeout.
            let answered = Mutex(false)
            let answer: @Sendable (RunResult) -> Void = { result in
                let first = answered.withLock { done in
                    defer { done = true }
                    return !done
                }
                if first { continuation.resume(returning: result) }
            }
            // Both pipes are drained while the tool runs, so a long answer cannot block it.
            let collected = Mutex<(out: Data?, err: Data?)>((nil, nil))
            let group = DispatchGroup()
            for (pipe, isOutput) in [(stdout, true), (stderr, false)] {
                group.enter()
                DispatchQueue.global(qos: .userInitiated).async {
                    let data = pipe.fileHandleForReading.readDataToEndOfFile()
                    collected.withLock { if isOutput { $0.out = data } else { $0.err = data } }
                    group.leave()
                }
            }
            group.enter()
            process.terminationHandler = { _ in group.leave() }
            do {
                try process.run()
            } catch {
                // Close the write ends so the readers finish, then report.
                stdout.fileHandleForWriting.closeFile()
                stderr.fileHandleForWriting.closeFile()
                group.leave()
                answer(.failure("could not start the tool"))
                return
            }
            // The parent's copies of the write ends must close, or the readers never see the end.
            stdout.fileHandleForWriting.closeFile()
            stderr.fileHandleForWriting.closeFile()

            let seconds = Double(timeout.components.seconds) + Double(timeout.components.attoseconds) / 1e18
            DispatchQueue.global().asyncAfter(deadline: .now() + seconds) {
                // Not waiting for the pipes here: something the tool started could hold them open.
                if process.isRunning { process.terminate() }
                answer(.failure("timed out"))
            }
            group.notify(queue: .global()) {
                let data = collected.withLock { $0 }
                answer(
                    .success(
                        Output(status: process.terminationStatus, stdout: data.out ?? Data(), stderr: data.err ?? Data())))
            }
        }
    }
}
#endif
