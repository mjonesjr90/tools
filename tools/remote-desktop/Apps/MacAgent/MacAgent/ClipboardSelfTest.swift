#if DEBUG
import AppKit
import Foundation
import RDProtocol
import RDSession
import RDTransport
import Synchronization

/// Debug only (M7-DESIGN §6): the clipboard scenario of the self-test. An agent session and a viewer session over
/// loopback QUIC (port 7303), each with a `MacPasteboard` on its own uniquely named pasteboard, so the owner's
/// clipboard is never touched. Checks both directions, an image (PNG and TIFF), the echo rules, private items,
/// a request and the menu's switch. Runs after the video self-test (`-rd.selfTest YES`) or alone
/// (`-rd.clipboardSelfTest YES`). Writes step names and a `CLIPBOARD RESULT` line to `selftest.log`; never contents.
enum ClipboardSelfTest {
    static var isRequested: Bool { UserDefaults.standard.bool(forKey: "rd.clipboardSelfTest") }

    @MainActor
    static func run() async {
        let log = SelfTestLog()
        let agentBoard = MacPasteboard.uniquelyNamed("selftest-agent")
        let viewerBoard = MacPasteboard.uniquelyNamed("selftest-viewer")
        let agentClipboard = MacPasteboard(pasteboard: agentBoard)
        let viewerClipboard = MacPasteboard(pasteboard: viewerBoard)
        let state = ClipboardSelfTestState()

        let pair: LoopbackPair
        let listener: any TransportListener
        do {
            pair = try LoopbackPair()
            listener = try await QUICTransport(tls: pair.agentTLS).listen(on: .loopback(port: LoopbackPair.clipboardTestPort))
        } catch {
            log.write("CLIPBOARD RESULT fail listen: \(error)")
            agentBoard.releaseGlobally()
            viewerBoard.releaseGlobally()
            return
        }
        let agent = Task {
            do {
                for try await connection in listener.connections {
                    let session = AgentSession(
                        connection: connection,
                        configuration: .init(agentName: "Clipboard Self Test",
                                             capabilities: Capabilities(maxVideoWidth: 1920, maxVideoHeight: 1200)),
                        clipboard: agentClipboard)
                    state.agent.withLock { $0 = session }
                    let events = Task {
                        for await event in session.clipboardEvents { state.agentEvents.withLock { $0.append(event) } }
                    }
                    _ = await session.run()
                    events.cancel()
                    return
                }
            } catch {}
        }

        let hello = Hello(deviceName: "Clipboard Self Test", deviceModel: "Mac", appVersion: "debug",
                          capabilities: Capabilities(maxVideoWidth: 1920, maxVideoHeight: 1200,
                                                     features: [Capabilities.clipboardFeature]))
        var configuration = ClientSession.Configuration(hello: hello)
        configuration.clipboardPolicy = ClipboardPolicy(push: true)
        let client = ClientSession(transport: QUICTransport(tls: pair.clientTLS),
                                   endpoint: Endpoint(host: "127.0.0.1", port: LoopbackPair.clipboardTestPort),
                                   configuration: configuration, clipboard: viewerClipboard)
        let events = Task {
            for await event in client.clipboardEvents { state.viewerEvents.withLock { $0.append(event) } }
        }
        let run = Task { await client.run() }

        func waitUntil(_ timeout: Duration = .seconds(3), _ condition: () -> Bool) async -> Bool {
            let deadline = ContinuousClock.now + timeout
            while !condition() {
                if ContinuousClock.now > deadline { return false }
                try? await Task.sleep(for: .milliseconds(20))
            }
            return true
        }
        func viewerEvents() -> [ClipboardEvent] { state.viewerEvents.withLock { $0 } }
        func received() -> Int { viewerEvents().filter { if case .received = $0 { true } else { false } }.count }
        var passed = 0
        var failures: [String] = []
        func check(_ name: String, _ ok: Bool) {
            log.write("CLIPBOARD \(name) \(ok ? "ok" : "FAIL")")
            if ok { passed += 1 } else { failures.append(name) }
        }

        // 0. The agent's status reaches the viewer once the session is up; nothing is sent at connect.
        check("status", await waitUntil {
            viewerEvents().contains { if case .status(let status) = $0 { status.canRead } else { false } }
        })
        try? await Task.sleep(for: .milliseconds(600))   // one poll, so the baseline is taken

        // 1. Mac → viewer: text and RTF, pushed by the poll.
        let text = "rd clipboard self test \(UUID().uuidString)"
        let attributed = NSAttributedString(string: text)
        let rtf = attributed.rtf(from: NSRange(location: 0, length: attributed.length), documentAttributes: [:]) ?? Data()
        agentBoard.clearContents()
        agentBoard.setString(text, forType: .string)
        agentBoard.setData(rtf, forType: .rtf)
        check("mac→viewer text+rtf", await waitUntil {
            viewerBoard.string(forType: .string) == text && viewerBoard.data(forType: .rtf) == rtf
        })

        // 2. Echo: the viewer offering back what it just received is not sent.
        let agentCount = agentBoard.changeCount
        let echo = await client.sendClipboard(ClipboardContent(text: text, rtf: rtf), changeCount: viewerBoard.changeCount)
        check("viewer echo not sent", echo == .unchanged && agentBoard.changeCount == agentCount)

        // 3. Viewer → Mac: an image and text, as the Paste button sends them.
        let png = testPNG()
        let caption = "rd clipboard image \(UUID().uuidString)"
        viewerBoard.clearContents()
        viewerBoard.setString(caption, forType: .string)
        viewerBoard.setData(png, forType: .png)
        let viewerCount = await viewerClipboard.changeCount()
        if case .content(let content, _) = await viewerClipboard.read(limits: .init()) {
            let result = await client.sendClipboard(content, changeCount: viewerCount, force: true)
            check("viewer→mac png+text", result == .applied && agentBoard.data(forType: .png) == png
                  && agentBoard.string(forType: .string) == caption)
        } else {
            check("viewer→mac png+text", false)
        }

        // 4. Echo: the agent does not send back what it was just given.
        let before = received()
        try? await Task.sleep(for: .milliseconds(1600))
        check("mac echo not sent", received() == before && viewerBoard.changeCount == viewerCount)

        // 5. A TIFF on the Mac arrives as PNG.
        agentBoard.clearContents()
        agentBoard.setData(NSBitmapImageRep(data: png)?.tiffRepresentation ?? Data(), forType: .tiff)
        check("mac tiff→viewer png", await waitUntil {
            viewerBoard.string(forType: .string) == nil
                && viewerBoard.data(forType: .png).flatMap { NSBitmapImageRep(data: $0) }?.pixelsWide == 64
        })

        // 6. A concealed item (a password manager's copy) is not sent.
        let secret = "rd clipboard private \(UUID().uuidString)"
        agentBoard.declareTypes([.string, MacPasteboard.concealedType], owner: nil)
        agentBoard.setString(secret, forType: .string)
        agentBoard.setData(Data(), forType: MacPasteboard.concealedType)
        check("private skipped", await waitUntil {
            state.agentEvents.withLock { $0.contains(.notSent(.concealed)) }
        } && viewerBoard.string(forType: .string) != secret)

        // 7. Nor on request.
        await client.requestClipboard()
        check("private request refused", await waitUntil { viewerEvents().contains(.requestFailed(.refused)) }
              && viewerBoard.string(forType: .string) != secret)

        // 8. With Include Private Items on, a request brings it.
        agentClipboard.includesPrivateItems = true
        await client.requestClipboard()
        check("private included on request", await waitUntil { viewerBoard.string(forType: .string) == secret })
        agentClipboard.includesPrivateItems = false

        // 9. Share Clipboard off: the viewer is told, and what it sends is refused.
        await state.agent.withLock { $0 }?.setClipboardEnabled(false)
        check("switch off status", await waitUntil {
            viewerEvents().contains { if case .status(let status) = $0 { status.reason == ClipboardStatus.reasonOff } else { false } }
        })
        let refused = await client.sendClipboard(ClipboardContent(text: caption + " off"),
                                                 changeCount: viewerBoard.changeCount, force: true)
        check("switch off refuses writes", refused == .refused && agentBoard.string(forType: .string) == secret)

        await client.stop()
        _ = await run.value
        events.cancel()
        await listener.stop()
        agent.cancel()
        agentBoard.releaseGlobally()
        viewerBoard.releaseGlobally()
        log.write("CLIPBOARD RESULT \(failures.isEmpty ? "pass" : "fail: " + failures.joined(separator: "; ")) "
                  + "checks=\(passed)/\(passed + failures.count)")
    }

    /// A 64×64 PNG with a gradient, made fresh each time.
    @MainActor
    static func testPNG() -> Data {
        guard let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 64, pixelsHigh: 64, bitsPerSample: 8,
                                         samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                         colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0) else { return Data() }
        let hue = Double.random(in: 0..<1)
        for x in 0..<64 {
            for y in 0..<64 {
                rep.setColor(NSColor(deviceHue: hue, saturation: Double(x) / 63, brightness: Double(y) / 63, alpha: 1),
                             atX: x, y: y)
            }
        }
        return rep.representation(using: .png, properties: [:]) ?? Data()
    }
}

/// In a Sendable box: a task capturing local `Mutex`es is not Sendable for the Xcode 26 compiler.
private final class ClipboardSelfTestState: Sendable {
    let agent = Mutex<AgentSession?>(nil)
    let agentEvents = Mutex<[ClipboardEvent]>([])
    let viewerEvents = Mutex<[ClipboardEvent]>([])
}
#endif
