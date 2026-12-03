import CoreGraphics
import Foundation
import RDInput
import RDProtocol
import RDTransport
import Synchronization

/// The agent's end of the input stream: decodes events, runs them through the `InputInjector` and
/// posts the results to the sink, and sends cursor reports back.
///
/// It reads the stream on the task that calls `serve` and never hops through the `AgentSession`
/// actor, so a keyframe send or a slow video start cannot delay a click. Everything it holds is
/// behind one lock, which also serializes posting: an event from the stream and a release from the
/// watchdog can never interleave.
final class InputReceiver: Sendable {
    private struct State {
        var injector = InputInjector()
        var streamedDisplay: UInt32?
        var epoch: UInt8?
        /// The `seq` of the last event applied (or deliberately dropped), for `CursorReport.ackSeq`.
        var lastSeq: UInt32 = 0
        var applied: UInt64 = 0
        var lastPing: ContinuousClock.Instant = .now
        var lastReport: CursorReport?
    }

    private let sink: any InputSink
    private let watchdogTimeout: Duration
    private let state = Mutex(State())
    private let reports: AsyncStream<CursorReport>
    private let reportContinuation: AsyncStream<CursorReport>.Continuation

    /// - Parameter watchdogTimeout: With something held and no ping for this long, everything is
    ///   released: the viewer vanished mid-press and the transport has not noticed yet.
    init(sink: any InputSink, watchdogTimeout: Duration) {
        self.sink = sink
        self.watchdogTimeout = watchdogTimeout
        // Latest wins: a report that waited behind a slow send is stale.
        (reports, reportContinuation) = AsyncStream.makeStream(bufferingPolicy: .bufferingNewest(1))
    }

    /// How many events have been injected. For logging; never log the events themselves.
    var appliedCount: UInt64 { state.withLock { $0.applied } }

    /// Video (re)started: absolute positions are on this display, and stale epochs are dropped.
    func setVideo(displayID: UInt32, epoch: UInt8) {
        state.withLock {
            $0.streamedDisplay = displayID
            $0.epoch = epoch
        }
        // Which display is streamed is part of every report.
        publishReport()
    }

    /// A control ping arrived: the viewer is alive.
    func notePing() {
        state.withLock { $0.lastPing = .now }
    }

    /// Releases every held key and button. Safe to call at any time, from anywhere, repeatedly.
    func releaseAll() {
        state.withLock { state in
            for event in state.injector.releaseAll() { sink.post(event) }
        }
    }

    /// Serves the input stream until it ends, then releases anything still held.
    func serve(_ stream: any TransportStream) async {
        state.withLock { $0.lastPing = .now }
        let reports = reports
        let writer = Task {
            for await report in reports {
                do {
                    try await stream.send(Data(InputCodec.encode(report).encoded()))
                } catch {
                    return
                }
            }
        }
        let watchdog = Task { [weak self, watchdogTimeout] in
            let interval = min(max(watchdogTimeout / 4, .milliseconds(20)), .milliseconds(250))
            while !Task.isCancelled {
                do { try await Task.sleep(for: interval) } catch { return }
                self?.watchdogFired()
            }
        }
        // Tell the viewer where the pointer is before it sends anything.
        publishReport()

        var decoder = FrameDecoder(maxPayloadSize: InputCodec.maxPayloadSize)
        do {
            while true {
                let chunk = try await stream.receive(atMost: 16 * 1024)
                let frames = try decoder.append(chunk.data)
                if !frames.isEmpty {
                    apply(frames)
                    publishReport()
                }
                if chunk.endOfStream { break }
            }
        } catch {
            // The stream or the connection ended, or a frame was oversized. Either way input is over.
        }
        watchdog.cancel()
        writer.cancel()
        releaseAll()
    }

    private func apply(_ frames: [Frame]) {
        let status = sink.status
        state.withLock { state in
            for frame in frames {
                // A frame kind or event type from the future, or one malformed event, is skipped.
                guard frame.kind == .input, let decoded = try? InputCodec.decodeEvent(frame) else { continue }
                state.lastSeq = decoded.seq
                guard status.enabled else {
                    // View-only: the event is acknowledged (so the viewer's bookkeeping moves on) but not injected.
                    for event in state.injector.releaseAll() { sink.post(event) }
                    continue
                }
                let time = ProcessInfo.processInfo.systemUptime
                let context = InjectionContext(
                    layout: sink.displayLayout(), streamedDisplay: state.streamedDisplay, epoch: state.epoch,
                    cursor: state.injector.wantsCursor(at: time) ? sink.cursorLocation() : nil, time: time)
                for event in state.injector.handle(decoded.event, context: context) { sink.post(event) }
                state.applied += 1
            }
        }
    }

    /// Queues a cursor report if anything in it changed.
    private func publishReport() {
        let report: CursorReport? = state.withLock { state in
            let time = ProcessInfo.processInfo.systemUptime
            // Just after a move our own value is ahead of what the Mac reports; otherwise the Mac
            // knows best (the real mouse may have moved).
            let point = state.injector.wantsCursor(at: time) ? (sink.cursorLocation() ?? state.injector.cursor) : state.injector.cursor
            var report = CursorReport(
                ackSeq: state.lastSeq, displayID: state.streamedDisplay ?? 0, x: 0, y: 0, visible: false,
                onStreamedDisplay: false)
            if let point, let position = sink.displayLayout().normalized(point) {
                report = CursorReport(
                    ackSeq: state.lastSeq, displayID: position.display, x: position.x, y: position.y, visible: true,
                    onStreamedDisplay: position.display == state.streamedDisplay)
            }
            guard report != state.lastReport else { return nil }
            state.lastReport = report
            return report
        }
        if let report { reportContinuation.yield(report) }
    }

    private func watchdogFired() {
        let enabled = sink.status.enabled
        state.withLock { state in
            guard state.injector.hasHeldInput else { return }
            if !enabled || ContinuousClock.now - state.lastPing > watchdogTimeout {
                for event in state.injector.releaseAll() { sink.post(event) }
            }
        }
        // Also notices the pointer being moved on the Mac itself.
        publishReport()
    }
}
