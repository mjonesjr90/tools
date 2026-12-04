import Foundation
import RDProtocol
import Synchronization

/// An in-memory `LocalClipboard` for tests and the loopback viewer: it holds one clipboard, counts
/// what the session asks of it, and can be told to refuse.
public final class RecordingClipboard: LocalClipboard {
    private struct State {
        var content: ClipboardContent?
        var changeCount: Int
        var skip: ClipboardRead.Skip?
        var denied = false
        var failsWrites = false
        var status = ClipboardStatus()
        var writeDelay: Duration?
        var changeCountCalls = 0
        var readCalls = 0
        var written: [ClipboardContent] = []
    }
    private let state: Mutex<State>

    public init(_ content: ClipboardContent? = nil, changeCount: Int = 1) {
        state = Mutex(State(content: content, changeCount: changeCount))
    }

    /// Copies as the user would: replaces the clipboard and moves the count.
    /// - Parameter skip: Mark the copy private (or a file, …): `read` then answers `.skipped`.
    @discardableResult
    public func copy(_ content: ClipboardContent?, skip: ClipboardRead.Skip? = nil) -> Int {
        state.withLock {
            $0.content = content
            $0.skip = skip
            $0.changeCount += 1
            return $0.changeCount
        }
    }

    /// What is on the clipboard now.
    public var content: ClipboardContent? { state.withLock { $0.content } }
    public var currentChangeCount: Int { state.withLock { $0.changeCount } }
    /// Everything the session wrote, in order.
    public var written: [ClipboardContent] { state.withLock { $0.written } }
    public var changeCountCalls: Int { state.withLock { $0.changeCountCalls } }
    public var readCalls: Int { state.withLock { $0.readCalls } }

    /// `read` answers `.denied`.
    public var denied: Bool {
        get { state.withLock { $0.denied } }
        set { state.withLock { $0.denied = newValue } }
    }

    /// `write` answers `nil`.
    public var failsWrites: Bool {
        get { state.withLock { $0.failsWrites } }
        set { state.withLock { $0.failsWrites = newValue } }
    }

    /// How long `write` takes.
    public var writeDelay: Duration? {
        get { state.withLock { $0.writeDelay } }
        set { state.withLock { $0.writeDelay = newValue } }
    }

    public var currentStatus: ClipboardStatus {
        get { state.withLock { $0.status } }
        set { state.withLock { $0.status = newValue } }
    }

    public func changeCount() async -> Int {
        state.withLock {
            $0.changeCountCalls += 1
            return $0.changeCount
        }
    }

    public func read(limits: ClipboardLimits) async -> ClipboardRead {
        state.withLock { state in
            state.readCalls += 1
            if state.denied { return .denied }
            if let skip = state.skip { return .skipped(skip) }
            guard let content = state.content, !content.isEmpty else { return .empty }
            let fitted = limits.fit(content)
            guard let kept = fitted.content else { return .skipped(.tooLarge) }
            return .content(kept, dropped: fitted.dropped)
        }
    }

    public func write(_ content: ClipboardContent) async -> Int? {
        if let delay = writeDelay { try? await Task.sleep(for: delay) }
        return state.withLock { state in
            guard !state.failsWrites else { return nil }
            state.content = content
            state.skip = nil
            state.changeCount += 1
            state.written.append(content)
            return state.changeCount
        }
    }

    public func status() async -> ClipboardStatus { currentStatus }
}
