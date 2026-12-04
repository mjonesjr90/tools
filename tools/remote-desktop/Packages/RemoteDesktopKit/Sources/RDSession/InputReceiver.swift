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
        /// The viewer listed `"cursor"`: it can read a `cursorShape` (an older viewer's input
        /// stream would end on a frame that large).
        var sendsShapes = false
        /// The current stream leaves the pointer out of the picture: the viewer draws it.
        var cursorLocal = false
        var shapes = ShapeTable()
        /// What the writer has not sent yet. Shapes go first, so a report never names one the
        /// viewer has not got; of reports only the newest matters.
        var unsentShapes: [CursorShape] = []
        var unsentReport: CursorReport?
    }

    /// Which pointer images the viewer has, by ID (docs/M4-DESIGN.md §5.2). IDs are 1…`capacity`;
    /// a new image takes a free ID or that of the image not seen for the longest time.
    struct ShapeTable {
        static let capacity = 32
        private var entries: [(id: UInt16, image: CursorImage, lastUsed: UInt64)] = []
        private var uses: UInt64 = 0

        /// - Returns: The image's ID, and the shape to send first if the viewer does not have
        ///   it. `nil` for an image that cannot be sent.
        mutating func id(for image: CursorImage) -> (id: UInt16, new: CursorShape?)? {
            uses += 1
            if let index = entries.firstIndex(where: { $0.image == image }) {
                entries[index].lastUsed = uses
                return (entries[index].id, nil)
            }
            let id: UInt16
            var replaced: Int?
            if entries.count < Self.capacity {
                id = UInt16(entries.count + 1)
            } else {
                let oldest = entries.indices.min { entries[$0].lastUsed < entries[$1].lastUsed }!
                id = entries[oldest].id
                replaced = oldest
            }
            let shape = CursorShape(
                id: id, width: image.width, height: image.height, hotX: image.hotX, hotY: image.hotY,
                pixelsPerPoint: image.pixelsPerPoint, png: image.png)
            // Too large or with fields that do not fit: not sent, the viewer keeps its arrow.
            guard (try? InputCodec.encode(shape)) != nil else { return nil }
            if let replaced { entries[replaced] = (id, image, uses) } else { entries.append((id, image, uses)) }
            return (id, shape)
        }
    }

    /// How often the pointer is looked at while the viewer draws it.
    static let localCursorInterval: Duration = .milliseconds(33)

    private let sink: any InputSink
    private let cursorShapes: (any CursorShapeSource)?
    private let watchdogTimeout: Duration
    private let state = Mutex(State())
    /// Wakes the writer: something in `State` is unsent.
    private let unsent: AsyncStream<Void>
    private let unsentContinuation: AsyncStream<Void>.Continuation

    /// - Parameter watchdogTimeout: With something held and no ping for this long, everything is
    ///   released: the viewer vanished mid-press and the transport has not noticed yet.
    init(sink: any InputSink, cursorShapes: (any CursorShapeSource)? = nil, watchdogTimeout: Duration) {
        self.sink = sink
        self.cursorShapes = cursorShapes
        self.watchdogTimeout = watchdogTimeout
        // Latest wins: a report that waited behind a slow send is stale.
        (unsent, unsentContinuation) = AsyncStream.makeStream(bufferingPolicy: .bufferingNewest(1))
    }

    /// The viewer can take pointer shapes (it listed `"cursor"`). Set before its input stream is served.
    func setSendsShapes(_ sendsShapes: Bool) {
        state.withLock { $0.sendsShapes = sendsShapes }
    }

    /// How many events have been injected. For logging; never log the events themselves.
    var appliedCount: UInt64 { state.withLock { $0.applied } }

    /// Video (re)started: absolute positions are on this display, and stale epochs are dropped.
    /// - Parameter cursorLocal: The stream has no pointer in it; the viewer draws its own, so
    ///   shapes are sent and the pointer is reported at 30 Hz.
    func setVideo(displayID: UInt32, epoch: UInt8, cursorLocal: Bool = false) {
        state.withLock {
            $0.streamedDisplay = displayID
            $0.epoch = epoch
            $0.cursorLocal = cursorLocal
        }
        // Which display is streamed is part of every report.
        publishReport()
    }

    /// Video stopped: nobody draws a pointer from the reports until the next start.
    func videoStopped() {
        state.withLock { $0.cursorLocal = false }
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
        let unsent = unsent
        let writer = Task { [weak self] in
            for await _ in unsent {
                guard let (shapes, report) = self?.takeUnsent() else { return }
                var data = Data()
                for shape in shapes {
                    if let frame = try? InputCodec.encode(shape) { data.append(contentsOf: frame.encoded()) }
                }
                if let report { data.append(contentsOf: InputCodec.encode(report).encoded()) }
                guard !data.isEmpty else { continue }
                do {
                    try await stream.send(data)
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
        // A pointer moved on the Mac itself, or a new shape, shows promptly while the viewer draws it.
        let cursorPoll = Task { [weak self] in
            while !Task.isCancelled {
                do { try await Task.sleep(for: Self.localCursorInterval) } catch { return }
                guard let self else { return }
                if self.state.withLock({ $0.cursorLocal }) { self.publishReport() }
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
        cursorPoll.cancel()
        writer.cancel()
        releaseAll()
    }

    private func takeUnsent() -> (shapes: [CursorShape], report: CursorReport?) {
        state.withLock { state in
            defer {
                state.unsentShapes = []
                state.unsentReport = nil
            }
            return (state.unsentShapes, state.unsentReport)
        }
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
        // Asked outside the lock, and only while a viewer draws the pointer.
        let wantsShape = cursorShapes != nil && state.withLock { $0.cursorLocal && $0.sendsShapes }
        let image = wantsShape ? cursorShapes?.currentCursor() : nil
        let changed: Bool = state.withLock { state in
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
            if let image, state.cursorLocal, state.sendsShapes, let shape = state.shapes.id(for: image) {
                report.shapeID = shape.id
                if let new = shape.new {
                    // An ID that is sent again replaces what waited under it.
                    state.unsentShapes.removeAll { $0.id == new.id }
                    state.unsentShapes.append(new)
                }
            }
            guard report != state.lastReport else { return false }
            state.lastReport = report
            state.unsentReport = report
            return true
        }
        if changed { unsentContinuation.yield() }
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
