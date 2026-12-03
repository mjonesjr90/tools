#if DEBUG
import CoreGraphics
import Foundation
import RDInput
import RDProtocol
import RDSecurity
import RDSession
import RDTransport
import Synchronization

/// Debug only: the loopback input checks of M2-DESIGN §5.2. `-rd.inputSelfTest recorded` runs an agent session with
/// a `RecordingInputSink` on port 7301 and drives it from a `ClientSession` with a scripted trackpad timeline;
/// `-rd.inputSelfTest real` does the same through `CGEventSink` (needs Accessibility) and checks the real cursor and
/// modifier state. Results go to `selftest.log` (see `SelfTestLog`). Logs counts and positions, never typed text.
enum InputSelfTest {
    enum Mode: String { case recorded, real }

    static var requestedMode: Mode? {
        UserDefaults.standard.string(forKey: "rd.inputSelfTest").flatMap(Mode.init(rawValue:))
    }

    static let port: UInt16 = 7301

    static func run(_ mode: Mode) async {
        let log = SelfTestLog()
        log.write("INPUT selftest mode=\(mode.rawValue) accessibility=\(await AccessibilityPermission.isGranted)")
        let recording: RecordingInputSink?
        let sink: any InputSink
        switch mode {
        case .recorded:
            let r = RecordingInputSink()
            recording = r
            sink = r
        case .real:
            recording = nil
            let real = CGEventSink()
            real.status = InputStatus(enabled: true, doubleClickMs: 500)
            sink = real
        }

        let listener: any TransportListener
        do {
            let p12 = try await DevIdentityStore().loadOrCreate()
            let identity = try TLSIdentity.importPKCS12(p12, passphrase: DevIdentityStore.passphrase)
            listener = try await QUICTransport(tls: .insecure(identity: identity)).listen(on: .loopback(port: port))
        } catch {
            log.write("INPUT RESULT fail listen: \(error)")
            return
        }
        let agent = Task {
            do {
                for try await connection in listener.connections {
                    let session = AgentSession(
                        connection: connection,
                        configuration: .init(agentName: "Input Self Test",
                                             capabilities: Capabilities(maxVideoWidth: 1920, maxVideoHeight: 1200)),
                        source: nil, inputSink: sink)
                    _ = await session.run()
                    return
                }
            } catch {}
        }

        let hello = Hello(deviceName: "Input Self Test", deviceModel: "Mac", appVersion: "debug",
                          capabilities: Capabilities(maxVideoWidth: 1920, maxVideoHeight: 1200,
                                                     features: [Capabilities.inputFeature]))
        let client = ClientSession(transport: QUICTransport(tls: .insecure()),
                                   endpoint: Endpoint(host: "127.0.0.1", port: port),
                                   configuration: .init(hello: hello))
        // In a Sendable box: a task capturing local `Mutex`es is not Sendable for the Xcode 26 compiler.
        let state = SelfTestState()
        let events = Task {
            for await event in client.events {
                switch event {
                case .cursor(let report):
                    state.ack.withLock { $0 = max($0, report.ackSeq) }
                    state.reports.withLock { $0 += 1 }
                case .inputStatus(let status): state.enabled.withLock { $0 = status.enabled }
                default: break
                }
            }
        }
        let run = Task { await client.run() }

        func waitUntil(timeout: Duration = .seconds(3), _ condition: () -> Bool) async -> Bool {
            let deadline = ContinuousClock.now + timeout
            while !condition() {
                if ContinuousClock.now > deadline { return false }
                try? await Task.sleep(for: .milliseconds(2))
            }
            return true
        }
        /// Sends events and returns the seq of the last one once the sender has numbered it (seqs are
        /// assigned after coalescing, when the sender drains the outbox).
        func send(_ events: [InputEvent]) async -> UInt32 {
            let before = client.inputSeq
            for event in events { client.sendInput(event) }
            _ = await waitUntil(timeout: .milliseconds(200)) { client.inputSeq > before }
            try? await Task.sleep(for: .milliseconds(20))   // let a second batch drain too
            return client.inputSeq
        }
        /// Sends one event and waits until the agent has applied it. Returns the round trip in ms.
        func sendAndWait(_ event: InputEvent) async -> Double? {
            let start = ContinuousClock.now
            let before = client.inputSeq
            client.sendInput(event)
            guard await waitUntil(timeout: .seconds(1), { client.inputSeq > before }) else { return nil }
            let target = client.inputSeq
            guard await waitUntil({ state.ack.withLock { $0 } >= target }) else { return nil }
            let elapsed = ContinuousClock.now - start
            return Double(elapsed.components.attoseconds) / 1e15 + Double(elapsed.components.seconds) * 1000
        }

        var failures: [String] = []
        // The first cursor report means the input stream is open; events sent before that are dropped.
        if await !waitUntil({ state.enabled.withLock { $0 } && state.reports.withLock { $0 } > 0 }) {
            failures.append("no enabled inputStatus or no cursor report")
        } else {
            // 1. A scripted trackpad timeline: move, tap, two-finger scroll.
            var trackpad = TrackpadInterpreter()
            var outputs: [TrackpadOutput] = []
            var t = ProcessInfo.processInfo.systemUptime
            outputs += trackpad.began([TouchSample(id: 1, location: CGPoint(x: 100, y: 100), time: t)])
            for step in 1...10 {
                t += 0.016
                outputs += trackpad.moved([TouchSample(id: 1, location: CGPoint(x: 100 + 6 * step, y: 100), time: t)])
            }
            t += 0.016
            outputs += trackpad.ended([TouchSample(id: 1, location: CGPoint(x: 160, y: 100), time: t)])
            t += 0.6
            outputs += trackpad.began([TouchSample(id: 2, location: CGPoint(x: 150, y: 150), time: t)])
            t += 0.05
            outputs += trackpad.ended([TouchSample(id: 2, location: CGPoint(x: 150, y: 150), time: t)])
            t += 0.6
            outputs += trackpad.began([TouchSample(id: 3, location: CGPoint(x: 100, y: 200), time: t),
                                       TouchSample(id: 4, location: CGPoint(x: 140, y: 200), time: t)])
            for step in 1...6 {
                t += 0.016
                outputs += trackpad.moved([TouchSample(id: 3, location: CGPoint(x: 100, y: 200 - 4 * step), time: t),
                                           TouchSample(id: 4, location: CGPoint(x: 140, y: 200 - 4 * step), time: t)])
            }
            t += 0.016
            outputs += trackpad.ended([TouchSample(id: 3, location: CGPoint(x: 100, y: 176), time: t),
                                       TouchSample(id: 4, location: CGPoint(x: 140, y: 176), time: t)])
            // Momentum is client-generated; skip it here so the real run doesn't scroll on.
            let inputs = outputs.compactMap { if case .input(let e) = $0 { e } else { nil } }
            let start = (mode == .real) ? CGEvent(source: nil)?.location : nil
            let target = await send(inputs)
            if target == 0 { failures.append("nothing sent") }
            if await !waitUntil({ state.ack.withLock { $0 } >= target }) { failures.append("timeline not acked") }
            log.write("INPUT timeline sent=\(inputs.count) seq=\(target)")
            if let recording {
                for event in recording.events { log.write("INPUT recorded \(event)") }
                if recording.events.isEmpty { failures.append("nothing injected") }
            }

            // 2. Round trip from sendInput to the matching ackSeq, 20 probes of one-point moves.
            var rtts: [Double] = []
            for i in 0..<20 {
                if let ms = await sendAndWait(.moveRelative(dx: i.isMultiple(of: 2) ? 1 : -1, dy: 0)) { rtts.append(ms) }
            }
            rtts.sort()
            if rtts.isEmpty { failures.append("no probe acked") } else {
                log.write(String(format: "INPUT rtt median=%.2fms min=%.2fms max=%.2fms",
                                 rtts[rtts.count / 2], rtts[0], rtts[rtts.count - 1]))
            }

            // 3. Real only: a 100-pt square read back from the real cursor, and Shift via flagsState.
            if mode == .real {
                for (dx, dy) in [(100.0, 0.0), (0, 100), (-100, 0), (0, -100)] {
                    let before = CGEvent(source: nil)?.location ?? .zero
                    _ = await sendAndWait(.moveRelative(dx: Float(dx), dy: Float(dy)))
                    try? await Task.sleep(for: .milliseconds(60))
                    let after = CGEvent(source: nil)?.location ?? .zero
                    let moved = CGPoint(x: after.x - before.x, y: after.y - before.y)
                    log.write("INPUT square step (\(dx),\(dy)) moved=(\(moved.x),\(moved.y))")
                    if abs(moved.x - dx) > 1.5 || abs(moved.y - dy) > 1.5 { failures.append("square step (\(dx),\(dy)) moved \(moved)") }
                }
                _ = await sendAndWait(.key(.shift, .down))
                try? await Task.sleep(for: .milliseconds(60))
                let shiftDown = CGEventSource.flagsState(.hidSystemState).contains(.maskShift)
                _ = await sendAndWait(.key(.shift, .up))
                try? await Task.sleep(for: .milliseconds(60))
                let shiftUp = CGEventSource.flagsState(.hidSystemState).contains(.maskShift)
                log.write("INPUT shift down=\(shiftDown) afterUp=\(shiftUp)")
                if !shiftDown || shiftUp { failures.append("shift state down=\(shiftDown) up=\(shiftUp)") }
                // Put the cursor back where the timeline started.
                if let start, let now = CGEvent(source: nil)?.location {
                    _ = await sendAndWait(.moveRelative(dx: Float(start.x - now.x), dy: Float(start.y - now.y)))
                }
            }
        }

        await client.stop()
        _ = await run.value
        await events.value
        await listener.stop()
        agent.cancel()
        log.write("INPUT RESULT \(failures.isEmpty ? "pass" : "fail: " + failures.joined(separator: "; "))")
    }
}
#endif

private final class SelfTestState: Sendable {
    let ack = Mutex<UInt32>(0)
    let reports = Mutex(0)
    let enabled = Mutex(false)
}

