import Foundation
import RDProtocol
import RDTransport
import Synchronization

/// Clipboard traffic for one session, either side (docs/M7-DESIGN.md §3–§5): sends a clipboard on
/// its own unidirectional stream, paced and superseded by a newer one; receives, checks, writes
/// and acknowledges the peer's; and, for the agent, watches the local change count.
///
/// The sessions create one when both sides list the `"clipboard"` feature and route clipboard
/// streams and control messages here.
actor ClipboardChannel {
    struct Configuration: Sendable {
        /// The most this side accepts from the peer.
        var receiveLimits = ClipboardLimits()
        var pollInterval: Duration = .milliseconds(500)
        var chunkSize = 16 * 1024
        /// How long a transfer waits for the peer's answer once it is fully sent.
        var ackTimeout: Duration = .seconds(10)
    }

    private let connection: any TransportConnection
    private let clipboard: any LocalClipboard
    private let configuration: Configuration
    private let sendControl: @Sendable (ControlMessage) async -> Void
    /// The rate transfers may be written at right now, in bytes per second; `nil` does not pace.
    private let pace: @Sendable () async -> Int?
    private let events: AsyncStream<ClipboardEvent>.Continuation

    private var filter: ClipboardEchoFilter?
    private var closed = false
    /// A write of the peer's clipboard is in progress: its change count is not a local copy.
    private var writing = false

    // Sending
    private var nextSequence: UInt32 = 0
    /// The newest sequence handed to `transmit`. A transfer that is no longer the newest stops.
    private let newestSequence = Mutex<UInt32>(0)
    private struct Pending {
        var digest: ClipboardDigest
        var changeCount: Int
        var waiter: CheckedContinuation<ClipboardAck.Result, Never>?
        var result: ClipboardAck.Result?
    }
    private var pending: [UInt32: Pending] = [:]
    private var tasks: [Task<Void, Never>] = []

    // Receiving
    private var lastAppliedSequence: UInt32 = 0

    // Agent
    private var enabled = true
    private var policy: ClipboardPolicy?
    private var lastStatus: ClipboardStatus?
    private var pollTask: Task<Void, Never>?

    init(
        connection: any TransportConnection, clipboard: any LocalClipboard, configuration: Configuration,
        events: AsyncStream<ClipboardEvent>.Continuation,
        pace: @escaping @Sendable () async -> Int?, sendControl: @escaping @Sendable (ControlMessage) async -> Void
    ) {
        self.connection = connection
        self.clipboard = clipboard
        self.configuration = configuration
        self.events = events
        self.pace = pace
        self.sendControl = sendControl
    }

    /// Takes the clipboard as it is as the baseline: what is there at connect is not sent.
    func start() async {
        guard filter == nil else { return }
        let count = await clipboard.changeCount()
        if filter == nil { filter = ClipboardEchoFilter(baselineChangeCount: count) }
    }

    func close() {
        closed = true
        pollTask?.cancel()
        for task in tasks { task.cancel() }
        tasks.removeAll()
        for sequence in pending.keys { resolve(sequence, .failed) }
    }

    // MARK: Sending

    /// Sends `content`, read at local change count `changeCount`, and waits for the peer's answer.
    /// - Parameters:
    ///   - limits: What the peer takes; representations over a cap are left out.
    ///   - force: Send even if the peer is known to hold it already.
    /// - Returns: The peer's answer; `.unchanged` without sending for an echo; `.tooLarge` if
    ///   nothing fits; `.superseded` if a newer copy overtook this one; `.failed` on no answer.
    @discardableResult
    func send(
        _ content: ClipboardContent, changeCount: Int, reason: ClipboardTransfer.Reason, limits: ClipboardLimits,
        force: Bool
    ) async -> ClipboardAck.Result {
        await start()
        guard !closed else { return .failed }
        guard let fitted = limits.fit(content).content else {
            filter?.noteSeen(changeCount: changeCount)
            events.yield(.notSent(.tooLarge))
            return .tooLarge
        }
        let digest = fitted.digest
        if filter?.shouldSend(digest, changeCount: changeCount) == false, !force { return .unchanged }

        nextSequence &+= 1
        let sequence = nextSequence
        newestSequence.withLock { $0 = sequence }
        // An older transfer that is still waiting has been overtaken.
        for older in pending.keys where older < sequence { resolve(older, .superseded) }
        pending[sequence] = Pending(digest: digest, changeCount: changeCount)

        let body = ClipboardCodec.encode(ClipboardTransfer(sequence: sequence, reason: reason, content: fitted))
        let sent = await transmit(body, sequence: sequence)
        let result: ClipboardAck.Result
        if !sent {
            result = newestSequence.withLock { $0 } == sequence ? .failed : .superseded
            pending[sequence] = nil
        } else {
            result = await answer(for: sequence)
        }
        if result == .applied || result == .unchanged {
            filter?.didSend(digest, changeCount: changeCount)
        }
        events.yield(.sent(fitted.summary, result))
        return result
    }

    /// Writes one transfer on its own stream, in pieces, no faster than `pace` allows.
    /// - Returns: False if the stream failed or a newer transfer took over; the stream is then
    ///   ended short, which the receiver cannot decode and drops.
    private nonisolated func transmit(_ body: Data, sequence: UInt32) async -> Bool {
        guard let stream = try? await connection.openStream(.clipboard, direction: .unidirectional) else { return false }
        var offset = 0
        let clock = ContinuousClock()
        var due = clock.now
        while offset < body.count {
            guard newestSequence.withLock({ $0 }) == sequence, !Task.isCancelled else {
                try? await stream.send(Data(), endOfStream: true)
                return false
            }
            let end = min(offset + configuration.chunkSize, body.count)
            do {
                try await stream.send(body.subdata(in: offset..<end), endOfStream: end == body.count)
            } catch {
                return false
            }
            if end < body.count, let rate = await pace(), rate > 0 {
                // Each piece earns its share of time; a slow send has already used some of it.
                due = max(due, clock.now - .milliseconds(50)) + .seconds(Double(end - offset) / Double(rate))
                try? await clock.sleep(until: due)
            }
            offset = end
        }
        return true
    }

    /// Waits for the peer's `clipboardAck` for `sequence`.
    private func answer(for sequence: UInt32) async -> ClipboardAck.Result {
        guard !closed, var entry = pending[sequence] else { return .failed }
        if let result = entry.result {
            pending[sequence] = nil
            return result
        }
        let timeout = configuration.ackTimeout
        let timer = Task { [weak self] in
            do { try await Task.sleep(for: timeout) } catch { return }
            await self?.resolve(sequence, .failed)
        }
        defer { timer.cancel() }
        return await withCheckedContinuation { continuation in
            entry.waiter = continuation
            pending[sequence] = entry
        }
    }

    private func resolve(_ sequence: UInt32, _ result: ClipboardAck.Result) {
        guard var entry = pending[sequence] else { return }
        if let waiter = entry.waiter {
            pending[sequence] = nil
            waiter.resume(returning: result)
        } else if entry.result == nil {
            // Still being written: `answer(for:)` picks this up.
            entry.result = result
            pending[sequence] = entry
        }
    }

    /// The peer's `clipboardAck`.
    func handle(_ ack: ClipboardAck) {
        guard ack.sequence != 0 else {
            // The answer to a request that sent no transfer.
            events.yield(.requestFailed(ack.result))
            return
        }
        resolve(ack.sequence, ack.result)
    }

    // MARK: Receiving

    /// Serves one clipboard stream from the peer (its kind byte already read): reads it within the
    /// limits, writes it to the local clipboard and answers.
    nonisolated func serve(_ stream: any TransportStream) async {
        let limit = configuration.receiveLimits.maxTransferBytes
        var data = Data()
        var head: ClipboardCodec.Head?
        var oversize = false
        do {
            while true {
                let chunk = try await stream.receive(atMost: 64 * 1024)
                if !oversize {
                    data.append(chunk.data)
                    if head == nil, data.count >= ClipboardCodec.headSize {
                        // Not a body we understand: nothing to answer, and nothing worth keeping.
                        guard let decoded = try? ClipboardCodec.decodeHead(data) else { oversize = true; data = Data(); continue }
                        head = decoded
                    }
                    if data.count > limit {
                        // Refused unread: the rest is drained without being kept.
                        oversize = true
                        data = Data()
                    }
                }
                if chunk.endOfStream { break }
            }
        } catch {
            return
        }
        guard let head else { return }
        if oversize {
            await acknowledge(head.sequence, .tooLarge)
            return
        }
        do {
            await apply(try ClipboardCodec.decode(data, limits: configuration.receiveLimits))
        } catch ClipboardCodecError.tooLarge {
            await acknowledge(head.sequence, .tooLarge)
        } catch ClipboardCodecError.unsupported {
            await acknowledge(head.sequence, .unsupported)
        } catch {
            // Cut short (superseded) or malformed: dropped without an answer.
        }
    }

    private func apply(_ transfer: ClipboardTransfer) async {
        await start()
        guard !closed, transfer.sequence > lastAppliedSequence else { return }
        guard enabled else {
            await acknowledge(transfer.sequence, .refused)
            return
        }
        // One write at a time, in sequence order.
        while writing {
            try? await Task.sleep(for: .milliseconds(2))
            guard !closed, transfer.sequence > lastAppliedSequence else { return }
        }
        lastAppliedSequence = transfer.sequence
        writing = true
        defer { writing = false }
        let digest = transfer.content.digest
        let summary = transfer.content.summary
        let count = await clipboard.changeCount()
        guard filter?.shouldWrite(digest, changeCount: count) != false else {
            // Already on this clipboard: still reported, so a viewer that asked ("Get Mac Clipboard") hears back.
            events.yield(.received(summary))
            await acknowledge(transfer.sequence, .unchanged, summary)
            return
        }
        guard let written = await clipboard.write(transfer.content) else {
            await acknowledge(transfer.sequence, .failed, summary)
            return
        }
        filter?.didWrite(digest, changeCount: written)
        events.yield(.received(summary))
        await acknowledge(transfer.sequence, .applied, summary)
    }

    private func acknowledge(_ sequence: UInt32, _ result: ClipboardAck.Result, _ summary: ClipboardSummary? = nil) async {
        await sendControl(.clipboardAck(ClipboardAck(sequence: sequence, result: result, summary: summary)))
    }

    // MARK: Agent

    /// Starts telling the viewer the clipboard's status and, while its policy says `push`, watching
    /// the local change count.
    func startWatching() {
        guard pollTask == nil, !closed else { return }
        let interval = configuration.pollInterval
        pollTask = Task { [weak self] in
            await self?.start()
            while !Task.isCancelled {
                await self?.poll()
                do { try await Task.sleep(for: interval) } catch { return }
            }
        }
    }

    /// The agent's own switch ("Share Clipboard"). Off: nothing is read, sent or written.
    func setEnabled(_ enabled: Bool) async {
        guard enabled != self.enabled else { return }
        self.enabled = enabled
        if enabled { await rebase() }
        await refreshStatus()
    }

    /// The viewer's `clipboardPolicy`.
    func setPolicy(_ policy: ClipboardPolicy) async {
        let wasPushing = self.policy?.push == true
        self.policy = policy
        // Only copies made from now on travel, not what was copied while pushing was off.
        if policy.push, !wasPushing { await rebase() }
    }

    /// The viewer's `clipboardRequest`: send what is there now, once, whatever the policy says.
    func handle(_ request: ClipboardRequest) async {
        guard !closed else { return }
        guard enabled else {
            await acknowledge(0, .refused)
            return
        }
        await start()
        let count = await clipboard.changeCount()
        switch await clipboard.read(limits: request.limits) {
        case .content(let content, _):
            spawn { await $0.send(content, changeCount: count, reason: .requested, limits: request.limits, force: true) }
        case .empty:
            await acknowledge(0, .empty)
        case .skipped(.tooLarge):
            await acknowledge(0, .tooLarge)
        case .skipped, .denied:
            await acknowledge(0, .refused)
        }
    }

    private func rebase() async {
        await start()
        filter?.noteSeen(changeCount: await clipboard.changeCount())
    }

    private func refreshStatus() async {
        let status = enabled ? await clipboard.status() : .off
        guard status != lastStatus, !closed else { return }
        lastStatus = status
        await sendControl(.clipboardStatus(status))
    }

    private func poll() async {
        guard !closed else { return }
        await refreshStatus()
        guard enabled, let policy, policy.push, !writing, lastStatus?.canRead != false else { return }
        let count = await clipboard.changeCount()
        // Checked again: a write of the viewer's clipboard may have begun while we asked.
        guard !writing, !closed, filter?.shouldRead(changeCount: count) == true else { return }
        switch await clipboard.read(limits: policy.limits) {
        case .content(let content, _):
            // Not awaited: the answer can take seconds, and the next copy must not wait for it.
            filter?.noteSeen(changeCount: count)
            spawn { await $0.send(content, changeCount: count, reason: .copy, limits: policy.limits, force: false) }
        case .empty, .denied:
            filter?.noteSeen(changeCount: count)
        case .skipped(let skip):
            filter?.noteSeen(changeCount: count)
            events.yield(.notSent(skip))
        }
    }

    private func spawn(_ operation: @escaping @Sendable (ClipboardChannel) async -> Void) {
        tasks.removeAll { $0.isCancelled }
        tasks.append(Task { [weak self] in
            guard let self else { return }
            await operation(self)
        })
    }
}
