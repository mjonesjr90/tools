import Foundation
import RDProtocol
import RDTransport
import Synchronization
import Testing
@testable import RDSession

private func hello(clipboard: Bool = true) -> Hello {
    Hello(
        deviceName: "Test iPhone", deviceModel: "iPhone18,1", appVersion: "0.7",
        capabilities: Capabilities(
            maxVideoWidth: 2868, maxVideoHeight: 1320, maxFps: 60,
            features: ["datagrams"] + (clipboard ? [Capabilities.clipboardFeature] : [])))
}

private func image(_ bytes: Int, fill: UInt8 = 0x5A) -> ClipboardContent {
    ClipboardContent(image: .init(type: .png, data: Data(repeating: fill, count: bytes)))
}

private final class ClipboardLog: Sendable {
    private let events = Mutex<[ClipboardEvent]>([])
    func append(_ event: ClipboardEvent) { events.withLock { $0.append(event) } }
    var all: [ClipboardEvent] { events.withLock { $0 } }
    var statuses: [ClipboardStatus] { all.compactMap { if case .status(let status) = $0 { status } else { nil } } }
    var received: [ClipboardSummary] { all.compactMap { if case .received(let summary) = $0 { summary } else { nil } } }
}

/// Clipboard sharing end to end over the in-memory transport, with a scripted pasteboard on each
/// side (docs/M7-DESIGN.md §5, §6).
@Suite struct ClipboardSessionTests {
    private struct Rig {
        let mac: RecordingClipboard
        let phone: RecordingClipboard
        let harness: Harness
        let client: ClientSession
        let run: Task<SessionEndReason, Never>
        let phoneLog = ClipboardLog()
        let macLog = ClipboardLog()

        /// - Parameter throttle: Shapes the agent's sends, as a slow link would.
        init(
            mac: RecordingClipboard? = RecordingClipboard(ClipboardContent(text: "old mac"), changeCount: 10),
            phone: RecordingClipboard? = RecordingClipboard(ClipboardContent(text: "old phone"), changeCount: 40),
            hello: Hello = hello(), policy: ClipboardPolicy? = ClipboardPolicy(push: true),
            agent configure: (inout AgentSession.Configuration) -> Void = { _ in },
            client configureClient: (inout ClientSession.Configuration) -> Void = { _ in },
            video: StartVideo? = nil, source: FakeVideoSource? = nil, link: ThrottledTransport.Link? = nil
        ) async throws {
            self.mac = mac ?? RecordingClipboard()
            self.phone = phone ?? RecordingClipboard()
            var agentConfiguration = Samples.agent()
            agentConfiguration.clipboardPollInterval = .milliseconds(10)
            configure(&agentConfiguration)
            let transport = InMemoryTransport()
            let listenOn: any Transport = link.map { ThrottledTransport(transport, link: $0) } ?? transport
            let listener = try await listenOn.listen(on: .loopback(port: 0))
            let agent = Task { [macLog] in
                for try await connection in listener.connections {
                    let session = AgentSession(
                        connection: connection, configuration: agentConfiguration, source: source, clipboard: mac)
                    Task { for await event in session.clipboardEvents { macLog.append(event) } }
                    return session
                }
                throw TransportError.connectionClosed
            }
            harness = Harness(
                listener: listener, endpoint: Endpoint(host: "127.0.0.1", port: listener.port), agent: agent,
                agentResult: Task { await (try await agent.value).run() })
            var clientConfiguration = Samples.client(hello: hello, video: video)
            clientConfiguration.clipboardPolicy = policy
            configureClient(&clientConfiguration)
            let client = ClientSession(
                transport: transport, endpoint: harness.endpoint, configuration: clientConfiguration, clipboard: phone)
            self.client = client
            Task { [phoneLog] in for await event in client.clipboardEvents { phoneLog.append(event) } }
            run = Task { await client.run() }
        }

        /// The handshake is done and, where clipboards are shared, the agent has said so.
        func established(sharing: Bool = true) async throws {
            if sharing {
                try await eventually { [phoneLog] in !phoneLog.statuses.isEmpty }
            } else {
                try await eventually { [client] in
                    if case .ready = await client.state { true } else { false }
                }
            }
        }

        func finish() async throws {
            await client.stop()
            _ = try await within { await run.value }
            _ = try await within { try await harness.agentResult.value }
            await harness.listener.stop()
        }
    }

    // MARK: Negotiation

    @Test func bothSidesAdvertiseAndTheAgentReportsItsStatus() async throws {
        let rig = try await Rig()
        try await rig.established()
        #expect(await rig.client.isClipboardNegotiated)
        #expect(await rig.client.clipboardStatus == ClipboardStatus())
        #expect(await (try await rig.harness.agent.value).isClipboardNegotiated)
        guard case .ready(let ack) = await rig.client.state else {
            Issue.record("not ready")
            return
        }
        #expect(ack.capabilities.features.contains(Capabilities.clipboardFeature))
        #expect(ack.version == 1)
        try await rig.finish()
    }

    @Test func nothingIsSentAtConnect() async throws {
        let rig = try await Rig()
        try await rig.established()
        try await Task.sleep(for: .milliseconds(120))
        #expect(rig.phone.written.isEmpty && rig.mac.written.isEmpty)
        #expect(rig.mac.readCalls == 0 && rig.phone.readCalls == 0)
        #expect(rig.phone.content == ClipboardContent(text: "old phone"))
        try await rig.finish()
    }

    @Test func anAgentWithoutAClipboardDoesNotAdvertiseIt() async throws {
        let transport = InMemoryTransport()
        var configuration = Samples.agent()
        // Even if the configuration claims it.
        configuration.capabilities.features.append(Capabilities.clipboardFeature)
        let harness = try await Harness.start(listenOn: transport, configuration: configuration)
        let phone = RecordingClipboard()
        let client = ClientSession(
            transport: transport, endpoint: harness.endpoint, configuration: Samples.client(hello: hello()), clipboard: phone)
        let run = Task { await client.run() }
        try await eventually { if case .ready = await client.state { true } else { false } }
        guard case .ready(let ack) = await client.state else { return }
        #expect(!ack.capabilities.features.contains(Capabilities.clipboardFeature))
        #expect(await !client.isClipboardNegotiated)
        #expect(await client.sendClipboard(ClipboardContent(text: "x"), changeCount: 2) == .failed)
        await client.requestClipboard()
        await client.stop()
        _ = try await within { await run.value }
        await harness.listener.stop()
    }

    @Test func aViewerWithoutTheFeatureGetsNoClipboardTrafficAndTheMacIsNeverRead() async throws {
        let rig = try await Rig(hello: hello(clipboard: false))
        try await rig.established(sharing: false)
        #expect(await !rig.client.isClipboardNegotiated)
        rig.mac.copy(ClipboardContent(text: "secret on the mac"))
        try await Task.sleep(for: .milliseconds(100))
        #expect(rig.mac.changeCountCalls == 0 && rig.mac.readCalls == 0)
        #expect(rig.phone.written.isEmpty && rig.phoneLog.all.isEmpty)
        #expect(await rig.client.sendClipboard(ClipboardContent(text: "x"), changeCount: 41) == .failed)
        try await rig.finish()
    }

    @Test func aClipboardStreamNobodyAskedForIsDrainedAndTheSessionGoesOn() async throws {
        // What an M5 agent does with an M7 phone's stream, and the reverse: here an M7 agent whose
        // viewer did not list the feature gets one anyway.
        let transport = InMemoryTransport()
        let mac = RecordingClipboard()
        let listener = try await transport.listen(on: .loopback(port: 0))
        let agent = Task {
            for try await connection in listener.connections {
                return AgentSession(connection: connection, configuration: Samples.agent(), clipboard: mac)
            }
            throw TransportError.connectionClosed
        }
        let result = Task { await (try await agent.value).run() }
        let connection = try await transport.connect(to: Endpoint(host: "127.0.0.1", port: listener.port))
        let control = FramedStream(try await connection.openStream(.control, direction: .bidirectional))
        try await control.send(.hello(hello(clipboard: false)))
        let stream = try await connection.openStream(.clipboard, direction: .unidirectional)
        let body = ClipboardCodec.encode(ClipboardTransfer(sequence: 1, content: ClipboardContent(text: "uninvited")))
        try await stream.send(body, endOfStream: true)
        try await control.send(.ping(Ping(id: 1, sentAt: 1)))
        let answered = try await within {
            for try await message in control.controlMessages() {
                if case .pong = message { return true }
            }
            return false
        }
        #expect(answered)
        #expect(mac.written.isEmpty)
        await connection.close(.normal)
        _ = try await within { try await result.value }
        await listener.stop()
    }

    // MARK: Mac → phone

    @Test func aCopyOnTheMacReachesThePhoneAndDoesNotComeBack() async throws {
        let rig = try await Rig()
        try await rig.established()
        let copied = ClipboardContent(
            text: "from the mac", rtf: Data("{\\rtf1 from the mac}".utf8), image: .init(type: .png, data: Data(repeating: 7, count: 2000)))
        rig.mac.copy(copied)
        try await eventually { [phone = rig.phone] in phone.content == copied }
        try await eventually { [log = rig.macLog] in log.all.contains(.sent(copied.summary, .applied)) }
        try await eventually { [log = rig.phoneLog] in log.received == [copied.summary] }
        // The phone's write moved its count; nothing reads the phone, and the Mac is not written.
        try await Task.sleep(for: .milliseconds(80))
        #expect(rig.phone.readCalls == 0)
        #expect(rig.mac.written.isEmpty)
        #expect(rig.mac.readCalls == 1)
        #expect(rig.phone.written.count == 1)
        try await rig.finish()
    }

    @Test func theSameThingCopiedAgainIsNotSentAgainButSomethingElseIs() async throws {
        let rig = try await Rig()
        try await rig.established()
        rig.mac.copy(ClipboardContent(text: "one"))
        try await eventually { [phone = rig.phone] in phone.written.count == 1 }
        try await eventually { [log = rig.macLog] in log.all.count == 1 }
        rig.mac.copy(ClipboardContent(text: "one"))
        try await eventually { [mac = rig.mac] in mac.readCalls == 2 }
        try await Task.sleep(for: .milliseconds(50))
        #expect(rig.phone.written.count == 1)
        rig.mac.copy(ClipboardContent(text: "two"))
        try await eventually { [phone = rig.phone] in phone.content == ClipboardContent(text: "two") }
        try await rig.finish()
    }

    @Test func privateAndEmptyCopiesStayOnTheMac() async throws {
        let rig = try await Rig()
        try await rig.established()
        rig.mac.copy(ClipboardContent(text: "p4ssw0rd"), skip: .concealed)
        try await eventually { [log = rig.macLog] in log.all == [.notSent(.concealed)] }
        rig.mac.copy(ClipboardContent(text: "/Users/me/file.txt"), skip: .files)
        try await eventually { [log = rig.macLog] in log.all == [.notSent(.concealed), .notSent(.files)] }
        rig.mac.copy(nil)
        try await eventually { [mac = rig.mac] in mac.readCalls == 3 }
        try await Task.sleep(for: .milliseconds(50))
        #expect(rig.phone.written.isEmpty)
        // Each was looked at once, not on every poll.
        #expect(rig.mac.readCalls == 3)
        try await rig.finish()
    }

    @Test func withoutAPolicyOrWithPushOffTheMacIsNotRead() async throws {
        let rig = try await Rig(policy: nil)
        try await rig.established()
        rig.mac.copy(ClipboardContent(text: "not yet"))
        try await Task.sleep(for: .milliseconds(80))
        #expect(rig.mac.readCalls == 0 && rig.phone.written.isEmpty)

        // Turning push on does not send what was copied before.
        await rig.client.setClipboardPolicy(ClipboardPolicy(push: true))
        try await Task.sleep(for: .milliseconds(80))
        #expect(rig.phone.written.isEmpty)
        rig.mac.copy(ClipboardContent(text: "now"))
        try await eventually { [phone = rig.phone] in phone.content == ClipboardContent(text: "now") }

        await rig.client.setClipboardPolicy(ClipboardPolicy(push: false))
        try await Task.sleep(for: .milliseconds(40))
        let reads = rig.mac.readCalls
        rig.mac.copy(ClipboardContent(text: "off again"))
        try await Task.sleep(for: .milliseconds(80))
        #expect(rig.mac.readCalls == reads && rig.phone.written.count == 1)
        try await rig.finish()
    }

    @Test func thePolicysLimitsShapeWhatTheMacSends() async throws {
        let rig = try await Rig(policy: ClipboardPolicy(push: true, limits: ClipboardLimits(maxImageBytes: 1000)))
        try await rig.established()
        // Text with an image over the viewer's cap: the text goes alone.
        rig.mac.copy(ClipboardContent(text: "caption", image: .init(type: .png, data: Data(repeating: 1, count: 1001))))
        try await eventually { [phone = rig.phone] in phone.content == ClipboardContent(text: "caption") }
        // An image alone over the cap: nothing goes, and the menu is told.
        rig.mac.copy(image(1001))
        try await eventually { [log = rig.macLog] in log.all.contains(.notSent(.tooLarge)) }
        #expect(rig.phone.written.count == 1)
        // Low Data Mode: text only from now on.
        await rig.client.setClipboardPolicy(ClipboardPolicy(push: true, limits: .textOnly))
        try await Task.sleep(for: .milliseconds(40))
        rig.mac.copy(ClipboardContent(text: "plain", rtf: Data("{\\rtf1 plain}".utf8), image: .init(type: .png, data: Data([1, 2, 3]))))
        try await eventually { [phone = rig.phone] in phone.content == ClipboardContent(text: "plain") }
        try await rig.finish()
    }

    @Test func getMacClipboardFetchesWhatIsThereAndSaysWhyNot() async throws {
        let rig = try await Rig(policy: ClipboardPolicy(push: false))
        try await rig.established()
        await rig.client.requestClipboard()
        try await eventually { [phone = rig.phone] in phone.content == ClipboardContent(text: "old mac") }
        // Asked again with the same thing on both: acknowledged, not written twice.
        await rig.client.requestClipboard()
        try await eventually { [log = rig.macLog] in log.all.contains(.sent(ClipboardContent(text: "old mac").summary, .unchanged)) }
        #expect(rig.phone.written.count == 1)
        // The phone still hears back, so its "Asking the Mac…" ends (device report, M7 step 8).
        try await eventually { [log = rig.phoneLog] in log.received.count == 2 }

        rig.mac.copy(ClipboardContent(text: "p4ssw0rd"), skip: .concealed)
        await rig.client.requestClipboard()
        try await eventually { [log = rig.phoneLog] in log.all.contains(.requestFailed(.refused)) }
        rig.mac.copy(nil)
        await rig.client.requestClipboard()
        try await eventually { [log = rig.phoneLog] in log.all.contains(.requestFailed(.empty)) }
        rig.mac.copy(image(5000))
        await rig.client.requestClipboard(limits: .textOnly)
        try await eventually { [log = rig.phoneLog] in log.all.contains(.requestFailed(.tooLarge)) }
        #expect(rig.phone.written.count == 1)
        try await rig.finish()
    }

    // MARK: Phone → Mac

    @Test func thePhonesClipboardIsWrittenToTheMacAndNotSentBack() async throws {
        let rig = try await Rig()
        try await rig.established()
        let copied = ClipboardContent(text: "from the phone", image: .init(type: .jpeg, data: Data(repeating: 9, count: 3000)))
        let count = rig.phone.copy(copied)
        #expect(await rig.client.sendClipboard(copied, changeCount: count) == .applied)
        #expect(rig.mac.content == copied)
        try await eventually { [log = rig.phoneLog] in log.all.contains(.sent(copied.summary, .applied)) }
        try await eventually { [log = rig.macLog] in log.received == [copied.summary] }
        // The Mac's own write is not a copy: several polls later nothing has come back.
        try await Task.sleep(for: .milliseconds(80))
        #expect(rig.phone.written.isEmpty && rig.mac.readCalls == 0)

        // The same content again is an echo unless the user insists.
        #expect(await rig.client.sendClipboard(copied, changeCount: rig.phone.copy(copied)) == .unchanged)
        #expect(rig.mac.written.count == 1)
        #expect(await rig.client.sendClipboard(copied, changeCount: rig.phone.currentChangeCount, force: true) == .unchanged)
        #expect(rig.mac.written.count == 1)
        try await rig.finish()
    }

    @Test func whatTheMacJustSentIsNotSentBackByThePhone() async throws {
        let rig = try await Rig()
        try await rig.established()
        let copied = ClipboardContent(text: "round trip")
        rig.mac.copy(copied)
        try await eventually { [phone = rig.phone] in phone.content == copied }
        // The app reads its own pasteboard (it should not, but an eager caller might) and offers it.
        #expect(await rig.client.sendClipboard(copied, changeCount: rig.phone.currentChangeCount) == .unchanged)
        #expect(rig.mac.written.isEmpty)
        try await rig.finish()
    }

    @Test func theAgentRefusesWhatIsOverItsLimitsWithoutKeepingIt() async throws {
        let rig = try await Rig(agent: { $0.clipboardLimits = ClipboardLimits(maxTextBytes: 100, maxRTFBytes: 100, maxImageBytes: 1000) })
        try await rig.established()
        // One representation over its cap.
        let big = image(1001)
        #expect(await rig.client.sendClipboard(big, changeCount: rig.phone.copy(big)) == .tooLarge)
        // Far over everything: refused from the head alone.
        let huge = image(300_000)
        #expect(await rig.client.sendClipboard(huge, changeCount: rig.phone.copy(huge)) == .tooLarge)
        #expect(rig.mac.written.isEmpty)
        // The sender's own limits stop it before anything is sent.
        #expect(await rig.client.sendClipboard(huge, changeCount: rig.phone.currentChangeCount, limits: .textOnly) == .tooLarge)
        try await eventually { [log = rig.phoneLog] in log.all.contains(.notSent(.tooLarge)) }
        // And the session carries on.
        let small = ClipboardContent(text: "fits")
        #expect(await rig.client.sendClipboard(small, changeCount: rig.phone.copy(small)) == .applied)
        try await rig.finish()
    }

    @Test func aFailedWriteAndASwitchedOffAgentAreReported() async throws {
        let rig = try await Rig()
        try await rig.established()
        rig.mac.failsWrites = true
        let one = ClipboardContent(text: "one")
        #expect(await rig.client.sendClipboard(one, changeCount: rig.phone.copy(one)) == .failed)
        rig.mac.failsWrites = false

        let agent = try await rig.harness.agent.value
        await agent.setClipboardEnabled(false)
        try await eventually { [client = rig.client] in await client.clipboardStatus == .off }
        #expect(await rig.client.sendClipboard(one, changeCount: rig.phone.currentChangeCount) == .refused)
        rig.mac.copy(ClipboardContent(text: "while off"))
        await rig.client.requestClipboard()
        try await eventually { [log = rig.phoneLog] in log.all.contains(.requestFailed(.refused)) }
        try await Task.sleep(for: .milliseconds(60))
        #expect(rig.mac.readCalls == 0 && rig.mac.written.isEmpty && rig.phone.written.isEmpty)

        // Back on: what was copied while it was off stays; the next copy travels.
        await agent.setClipboardEnabled(true)
        try await eventually { [client = rig.client] in await client.clipboardStatus == ClipboardStatus() }
        try await Task.sleep(for: .milliseconds(60))
        #expect(rig.phone.written.isEmpty)
        rig.mac.copy(ClipboardContent(text: "back on"))
        try await eventually { [phone = rig.phone] in phone.content == ClipboardContent(text: "back on") }
        try await rig.finish()
    }

    @Test func aChangeOfTheMacsStatusReachesTheViewer() async throws {
        let rig = try await Rig()
        try await rig.established()
        let denied = ClipboardStatus(canRead: false, canWrite: true, reason: ClipboardStatus.reasonDenied)
        rig.mac.currentStatus = denied
        try await eventually { [client = rig.client] in await client.clipboardStatus == denied }
        try await eventually { [log = rig.phoneLog] in log.statuses == [ClipboardStatus(), denied] }
        // Unreadable: copies are not even looked at. Writing still works.
        rig.mac.copy(ClipboardContent(text: "unreadable"))
        try await Task.sleep(for: .milliseconds(60))
        #expect(rig.mac.readCalls == 0)
        let one = ClipboardContent(text: "one")
        #expect(await rig.client.sendClipboard(one, changeCount: rig.phone.copy(one)) == .applied)
        try await rig.finish()
    }

    @Test func noAnswerInTimeIsAFailure() async throws {
        let rig = try await Rig(client: { $0.clipboardAckTimeout = .milliseconds(60) })
        try await rig.established()
        rig.mac.writeDelay = .milliseconds(400)
        let one = ClipboardContent(text: "slow mac")
        #expect(await rig.client.sendClipboard(one, changeCount: rig.phone.copy(one)) == .failed)
        try await rig.finish()
    }

    // MARK: Pacing and supersede

    @Test func aTransferIsPacedAndANewerCopyOvertakesIt() async throws {
        // 512 KiB at 800 kbit/s would take five seconds.
        let rig = try await Rig(client: { $0.clipboardUploadBitrate = 800_000 })
        try await rig.established()
        let big = image(512 * 1024)
        let client = rig.client
        let phone = rig.phone
        let first = Task { await client.sendClipboard(big, changeCount: phone.copy(big)) }
        try await Task.sleep(for: .milliseconds(150))
        #expect(rig.mac.written.isEmpty)
        let small = ClipboardContent(text: "never mind, this")
        let started = ContinuousClock.now
        #expect(await client.sendClipboard(small, changeCount: phone.copy(small)) == .applied)
        #expect(ContinuousClock.now - started < .seconds(2) * ciSlack)
        #expect(try await within { await first.value } == .superseded)
        #expect(rig.mac.written == [small])
        try await rig.finish()
    }

    @Test func pacingSetsTheDurationOfATransfer() async throws {
        // 100 KiB at 1.6 Mbit/s (200 000 bytes/s): about half a second, not an instant.
        let rig = try await Rig(client: { $0.clipboardUploadBitrate = 1_600_000 })
        try await rig.established()
        let content = image(100 * 1024)
        let started = ContinuousClock.now
        #expect(await rig.client.sendClipboard(content, changeCount: rig.phone.copy(content)) == .applied)
        let elapsed = ContinuousClock.now - started
        #expect(elapsed > .milliseconds(300))
        #expect(elapsed < .seconds(3) * ciSlack)
        #expect(rig.mac.content == content)
        try await rig.finish()
    }

    @Test func theAgentPacesAgainstTheVideoBitrateAndVideoKeepsFlowing() async throws {
        // An 8 Mbit/s link carrying 2 Mbit/s of video; the clipboard may take half the video rate.
        let source = FakeVideoSource()
        let rig = try await Rig(
            agent: {
                $0.clipboardVideoShare = 0.5
                $0.clipboardMinBitrate = 100_000
            },
            video: StartVideo(maxWidth: 1920, maxHeight: 1200, fps: 30, maxBitrate: 2_000_000), source: source,
            link: ThrottledTransport.Link(megabitsPerSecond: 8))
        try await rig.established()
        let frames = Mutex(0)
        let client = rig.client
        Task {
            for await frame in client.frames {
                frames.withLock { $0 += 1 }
                await client.noteDisplayed(frame)
            }
        }
        try await eventually { await source.startRequests.count == 1 }
        await source.startPumping(share: 0.5)
        try await eventually { frames.withLock { $0 } > 5 }

        // 250 KiB at 1 Mbit/s (half of 2): two seconds. Unpaced on this link it would take 0.25 s.
        let content = image(250 * 1024)
        let before = frames.withLock { $0 }
        let started = ContinuousClock.now
        rig.mac.copy(content)
        try await eventually { [phone = rig.phone] in phone.content == content }
        let elapsed = ContinuousClock.now - started
        let during = frames.withLock { $0 } - before
        #expect(elapsed > .milliseconds(1200))
        #expect(elapsed < .seconds(6) * ciSlack)
        // 30 fps for the length of the transfer, with room for a slow runner: video did not stall.
        #expect(during > Int(elapsed / .seconds(1) * 30 * 0.5), "\(during) frames in \(elapsed)")
        await source.stopPumping()
        try await rig.finish()
    }

    @Test func withNoVideoTheAgentDoesNotPace() async throws {
        let rig = try await Rig()
        try await rig.established()
        let content = image(2 << 20)
        let started = ContinuousClock.now
        rig.mac.copy(content)
        try await eventually { [phone = rig.phone] in phone.content == content }
        #expect(ContinuousClock.now - started < .seconds(2) * ciSlack)
        try await rig.finish()
    }

    // MARK: Ends

    @Test func theEventStreamsFinishWithTheSessionAndAPendingSendFails() async throws {
        let rig = try await Rig()
        try await rig.established()
        rig.mac.writeDelay = .seconds(5)
        let one = ClipboardContent(text: "never answered")
        let client = rig.client
        let phone = rig.phone
        let pending = Task { await client.sendClipboard(one, changeCount: phone.copy(one)) }
        try await Task.sleep(for: .milliseconds(50))
        await client.stop()
        #expect(try await within { await pending.value } == .failed)
        _ = try await within { await rig.run.value }
        #expect(await client.sendClipboard(one, changeCount: 99) == .failed)
        await rig.harness.listener.stop()
    }
}
