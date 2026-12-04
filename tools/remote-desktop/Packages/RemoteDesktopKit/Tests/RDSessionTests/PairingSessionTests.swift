import Foundation
import RDProtocol
import RDSecurity
import RDTransport
import Synchronization
import Testing
@testable import RDSession

final class ManualClock: Sendable {
    private let value = Mutex(Date(timeIntervalSinceReferenceDate: 800_000_000))
    var now: Date { value.withLock { $0 } }
    func advance(_ seconds: TimeInterval) { value.withLock { $0 += seconds } }
}

/// Collects what the agent's accept loop did with each connection.
final class Outcomes<Value: Sendable>: Sendable {
    private let values = Mutex<[Value]>([])
    func append(_ value: Value) { values.withLock { $0.append(value) } }
    var all: [Value] { values.withLock { $0 } }
}

enum PairingFixtures {
    static let agentInfo = AgentInfo(
        id: "2F0C7F4E-1111-2222-3333-444455556666", name: "Test Mac", addresses: ["100.101.102.103", "fd7a:115c:a1e0::1234"],
        hostName: "test-mac.example.ts.net")
    static let device = DeviceInfo(name: "Test iPhone", model: "iPhone18,1", appVersion: "0.3")
    static let wrongToken = PairingToken(bytes: Array(repeating: 0xEE, count: 16))!
}

/// An agent on an in-memory transport that treats each connection the way the app will: a paired
/// certificate would get a session (not needed here), a pairing candidate gets a responder, and
/// anything else is closed, which is what a failed TLS handshake looks like to the client.
struct PairingRig: Sendable {
    let transport = InMemoryTransport()
    let clock = ManualClock()
    let store = InMemoryPairedDeviceStore()
    let authority: PairingAuthority
    let listener: any TransportListener
    let outcomes = Outcomes<Result<PairedDevice, PairingFailure>>()
    let agentIdentity: TLSIdentity
    let clientIdentity: TLSIdentity

    init(serve: Bool = true, requestTimeout: Duration = .seconds(5)) async throws {
        agentIdentity = try EphemeralIdentityStore().loadOrCreate(commonName: "rd-agent").tls
        clientIdentity = try EphemeralIdentityStore().loadOrCreate(commonName: "rd-client").tls
        let clock = clock
        authority = try PairingAuthority(store: store, now: { clock.now })
        listener = try await transport.listen(on: .loopback(port: 0))
        guard serve else { return }
        let listener = listener
        let authority = authority
        let outcomes = outcomes
        _ = Task {
            for try await connection in listener.connections {
                Task {
                    guard await authority.classify(connection.peerFingerprint) == .pairingCandidate else {
                        await connection.close(.unauthorized)
                        return
                    }
                    let responder = PairingResponder(
                        connection: connection, authority: authority, agent: PairingFixtures.agentInfo,
                        node: TailscalePeer(nodeID: "nTESTNODE", nodeName: "test-phone", userID: 42),
                        timeout: requestTimeout, wrongTokenDelay: .milliseconds(60), closeGrace: .milliseconds(500))
                    outcomes.append(await responder.run())
                }
            }
        }
    }

    /// The transport a device with `identity` connects through.
    func clientTransport(
        identity: TLSIdentity? = nil, seeingAgent agent: CertificateFingerprint? = nil
    ) -> any Transport {
        transport.with(
            .init(
                clientFingerprint: (identity ?? clientIdentity).certificateFingerprint,
                agentFingerprint: agent ?? agentIdentity.certificateFingerprint, clientAddress: "100.64.0.2",
                agentAddress: "100.101.102.103"))
    }

    func payload(_ token: PairingToken) -> PairingPayload {
        PairingPayload(
            address: "100.101.102.103", hostName: "test-mac.example.ts.net", port: listener.port, token: token,
            fingerprint: agentIdentity.certificateFingerprint, agentName: "Name In Code")
    }

    func pair(_ token: PairingToken, timeout: Duration = .seconds(5)) async throws(PairingError) -> PairedHost {
        let transport = clientTransport()
        return try await PairingClient.pair(
            with: payload(token), identity: clientIdentity, device: PairingFixtures.device,
            makeTransport: { _ in transport }, timeout: timeout)
    }

    func pairingError(_ token: PairingToken, timeout: Duration = .seconds(5)) async -> PairingError? {
        do {
            _ = try await pair(token, timeout: timeout)
            return nil
        } catch {
            return error
        }
    }
}

@Suite struct PairingSessionTests {
    @Test func theRightTokenPairs() async throws {
        let rig = try await PairingRig()
        let offer = await rig.authority.beginPairing()
        let host = try await rig.pair(offer.token)

        #expect(host.id == PairingFixtures.agentInfo.id)
        #expect(host.name == "Test Mac")
        #expect(host.addresses == ["100.101.102.103", "fd7a:115c:a1e0::1234", "test-mac.example.ts.net"])
        #expect(host.port == rig.listener.port)
        #expect(host.fingerprint == rig.agentIdentity.certificateFingerprint)
        #expect(!host.needsPairing)

        try await eventually { rig.outcomes.all.count == 1 }
        let device = try rig.outcomes.all[0].get()
        // The agent recorded the certificate it saw, and what the device called itself.
        #expect(device.fingerprint == rig.clientIdentity.certificateFingerprint)
        #expect(device.name == "Test iPhone" && device.model == "iPhone18,1")
        #expect(device.tailscaleNodeID == "nTESTNODE")
        #expect(rig.store.load() == [device])
        #expect(await rig.authority.pairingOffer == nil)

        // The code is used up: a second device with the same code finds no window.
        #expect(await rig.pairingError(offer.token) == .refused(.notPairing))
    }

    @Test func aWrongTokenIsRefusedAfterADelay() async throws {
        let rig = try await PairingRig()
        await rig.authority.beginPairing()
        let clock = ContinuousClock()
        let start = clock.now
        #expect(await rig.pairingError(PairingFixtures.wrongToken) == .refused(.badToken))
        #expect(clock.now - start >= .milliseconds(60))
        try await eventually { rig.outcomes.all == [.failure(.badToken)] }
        #expect(rig.store.load().isEmpty)
        // The window is still open for the right one.
        #expect(await rig.authority.pairingOffer != nil)
    }

    @Test func theFifthWrongTokenClosesTheWindow() async throws {
        let rig = try await PairingRig()
        let offer = await rig.authority.beginPairing()
        for _ in 0..<4 {
            #expect(await rig.pairingError(PairingFixtures.wrongToken) == .refused(.badToken))
        }
        #expect(await rig.pairingError(PairingFixtures.wrongToken) == .refused(.tooManyAttempts))
        #expect(await rig.pairingError(offer.token) == .refused(.notPairing))
        #expect(rig.store.load().isEmpty)
    }

    @Test func withoutAWindowNothingIsParsed() async throws {
        let rig = try await PairingRig()
        #expect(await rig.pairingError(PairingFixtures.wrongToken) == .refused(.notPairing))
        #expect(rig.outcomes.all.isEmpty)      // no responder ever ran
    }

    @Test func anExpiredCodeIsRefused() async throws {
        let rig = try await PairingRig()
        let offer = await rig.authority.beginPairing()
        rig.clock.advance(121)
        #expect(await rig.pairingError(offer.token) == .refused(.notPairing))
        #expect(rig.store.load().isEmpty)
    }

    /// A device that connected inside the window but asks after it ran out is told `expired`.
    @Test func aRequestThatArrivesAfterTheWindowRanOutIsToldExpired() async throws {
        let clock = ManualClock()
        let authority = try PairingAuthority(store: InMemoryPairedDeviceStore(), now: { clock.now })
        let offer = await authority.beginPairing()
        let fingerprint = CertificateFingerprint(sha256OfDER: Data("device".utf8))
        let (client, server) = InMemoryTransport.makePair(options: .init(clientFingerprint: fingerprint))
        let responder = PairingResponder(
            connection: server, authority: authority, agent: PairingFixtures.agentInfo, closeGrace: .milliseconds(100))
        let outcome = Task { await responder.run() }
        clock.advance(121)

        let stream = try await client.openStream(.pairing, direction: .bidirectional)
        let request = PairRequest(token: offer.token.base64URL, deviceName: "n", deviceModel: "m", appVersion: "1")
        try await stream.send(Data(try PairingCodec.encode(.pairRequest(request)).encoded()))
        let reply = try await within { try await stream.readToEnd(limit: 4096) }
        var decoder = FrameDecoder()
        let frames = try decoder.append(reply)
        #expect(try PairingCodec.decode(try #require(frames.first)) == .pairResult(.refused(.expired)))
        #expect(try await within { await outcome.value } == .failure(.expired))
    }

    @Test func aSilentConnectionIsDroppedAfterTheDeadline() async throws {
        let rig = try await PairingRig(requestTimeout: .milliseconds(80))
        await rig.authority.beginPairing()
        let connection = try await rig.clientTransport().connect(to: Endpoint(host: "ignored", port: rig.listener.port))
        // Open a stream of another kind and say nothing useful.
        let other = try await connection.openStream(.control, direction: .bidirectional)
        try await other.send(Data("hello?".utf8))
        try await eventually { rig.outcomes.all == [.failure(.noRequest)] }
        // The agent hung up.
        await #expect(throws: (any Error).self) {
            try await within { for try await _ in connection.inboundStreams {} }
        }
        #expect(await rig.authority.pairingOffer != nil)
    }

    @Test func anOversizedRequestIsDroppedUnread() async throws {
        let rig = try await PairingRig()
        await rig.authority.beginPairing()
        let connection = try await rig.clientTransport().connect(to: Endpoint(host: "ignored", port: rig.listener.port))
        let stream = try await connection.openStream(.pairing, direction: .bidirectional)
        // A frame that announces more than 1 KiB.
        let huge = Frame(kind: .control, payload: Array(repeating: UInt8(ascii: "x"), count: PairingCodec.maxPayloadSize + 1))
        try await stream.send(Data(huge.encoded()))
        try await eventually { rig.outcomes.all == [.failure(.noRequest)] }
        #expect(rig.store.load().isEmpty)
    }

    @Test func garbageInsteadOfARequestIsDropped() async throws {
        let rig = try await PairingRig()
        await rig.authority.beginPairing()
        let connection = try await rig.clientTransport().connect(to: Endpoint(host: "ignored", port: rig.listener.port))
        let stream = try await connection.openStream(.pairing, direction: .bidirectional)
        try await stream.send(Data(Frame(kind: .control, payload: Array("{not json".utf8)).encoded()))
        try await eventually { rig.outcomes.all == [.failure(.noRequest)] }
    }

    @Test func aTokenThatIsNotATokenCountsAsWrong() async throws {
        let rig = try await PairingRig()
        await rig.authority.beginPairing()
        let connection = try await rig.clientTransport().connect(to: Endpoint(host: "ignored", port: rig.listener.port))
        let stream = try await connection.openStream(.pairing, direction: .bidirectional)
        let request = PairRequest(token: "not base64url!", deviceName: "n", deviceModel: "m", appVersion: "1")
        try await stream.send(Data(try PairingCodec.encode(.pairRequest(request)).encoded()))
        try await eventually { rig.outcomes.all == [.failure(.badToken)] }
    }

    @Test func theWrongMacIsNotGivenTheToken() async throws {
        let rig = try await PairingRig()
        let offer = await rig.authority.beginPairing()
        let impostor = CertificateFingerprint(sha256OfDER: Data("another mac".utf8))
        let transport = rig.clientTransport(seeingAgent: impostor)
        await #expect(throws: PairingError.agentIdentityMismatch) {
            _ = try await PairingClient.pair(
                with: rig.payload(offer.token), identity: rig.clientIdentity, device: PairingFixtures.device,
                makeTransport: { _ in transport })
        }
        // The token never left the phone, so nothing was redeemed and the window is intact.
        try await eventually { rig.outcomes.all == [.failure(.noRequest)] }
        #expect(await rig.authority.pairingOffer == offer)
    }

    @Test func anUnreachableMacIsReportedAsSuch() async throws {
        let rig = try await PairingRig()
        var payload = rig.payload(PairingFixtures.wrongToken)
        payload.port = 1      // nothing listens there
        let transport = rig.clientTransport()
        do {
            _ = try await PairingClient.pair(
                with: payload, identity: rig.clientIdentity, device: PairingFixtures.device, makeTransport: { _ in transport })
            Issue.record("expected an error")
        } catch {
            guard case .unreachable = error else {
                Issue.record("expected unreachable, got \(error)")
                return
            }
        }
    }

    @Test func anAgentThatNeverAnswersTimesOut() async throws {
        let rig = try await PairingRig(serve: false)
        let offer = await rig.authority.beginPairing()
        // Hold the accepted connections open without serving them.
        let listener = rig.listener
        let held = Outcomes<any TransportConnection>()
        _ = Task { for try await connection in listener.connections { held.append(connection) } }
        #expect(await rig.pairingError(offer.token, timeout: .milliseconds(150)) == .timedOut)
    }

    @Test func theStoredHostComesFromTheAnswerAndTheCode() throws {
        let fingerprint = CertificateFingerprint(sha256OfDER: Data("agent".utf8))
        let payload = PairingPayload(
            address: "100.64.0.9", hostName: "code-name.example.ts.net", port: 7400, token: PairingFixtures.wrongToken,
            fingerprint: fingerprint, agentName: "Name In Code")
        let now = Date(timeIntervalSinceReferenceDate: 5)

        let bare = PairingClient.host(from: PairResult(ok: true), payload: payload, now: now)
        #expect(
            bare == PairedHost(
                id: fingerprint.hex, name: "Name In Code", addresses: ["100.64.0.9", "code-name.example.ts.net"], port: 7400,
                fingerprint: fingerprint, pairedAt: now))

        let full = PairingClient.host(
            from: PairResult(
                ok: true, agentID: "agent-1", agentName: "Agent Name", addresses: ["100.64.0.9", "fd7a:115c:a1e0::9", ""],
                hostName: "agent-name.example.ts.net"),
            payload: payload, now: now)
        #expect(full.id == "agent-1" && full.name == "Agent Name")
        #expect(full.addresses == ["100.64.0.9", "fd7a:115c:a1e0::9", "agent-name.example.ts.net"])
    }
}

/// The whole thing over real QUIC and real TLS on 127.0.0.1.
@Suite struct QUICPairingTests {
    /// An agent as the app will run it: mutual TLS from the authority, then per connection either
    /// a session (paired) or a pairing responder (window open).
    struct Agent: Sendable {
        let identity: TLSIdentity
        let authority: PairingAuthority
        let listener: any TransportListener
        let sessions = Outcomes<SessionEndReason>()
        let pairings = Outcomes<Result<PairedDevice, PairingFailure>>()

        init() async throws {
            identity = try EphemeralIdentityStore().loadOrCreate(commonName: "rd-agent").tls
            authority = try PairingAuthority(store: InMemoryPairedDeviceStore())
            listener = try await QUICTransport(tls: .agent(identity: identity, authority: authority))
                .listen(on: .loopback(port: 0))
            let listener = listener
            let authority = authority
            let sessions = sessions
            let pairings = pairings
            _ = Task {
                for try await connection in listener.connections {
                    Task {
                        switch await authority.classify(connection.peerFingerprint) {
                        case .paired:
                            sessions.append(await AgentSession(connection: connection, configuration: Samples.agent()).run())
                        case .pairingCandidate:
                            let responder = PairingResponder(
                                connection: connection, authority: authority, agent: PairingFixtures.agentInfo,
                                wrongTokenDelay: .milliseconds(50))
                            pairings.append(await responder.run())
                        case .unknown:
                            await connection.close(.unauthorized)
                        }
                    }
                }
            }
        }

        func payload(_ token: PairingToken) -> PairingPayload {
            PairingPayload(
                address: "127.0.0.1", port: listener.port, token: token, fingerprint: identity.certificateFingerprint,
                agentName: "Test Mac")
        }
    }

    @Test func pairThenConnectOnTheSameListener() async throws {
        let agent = try await Agent()
        let phone = try EphemeralIdentityStore().loadOrCreate(commonName: "rd-client").tls

        // Before pairing, and with no window open, the phone's certificate fails TLS.
        let early = ClientSession(
            transport: QUICTransport(tls: .client(identity: phone, pinning: agent.identity.certificateFingerprint)),
            endpoint: Endpoint(host: "127.0.0.1", port: agent.listener.port), configuration: Samples.client())
        #expect(try await within { await early.run() } == .notPaired)

        let offer = await agent.authority.beginPairing()
        let host = try await PairingClient.pair(with: agent.payload(offer.token), identity: phone, device: PairingFixtures.device)
        #expect(host.fingerprint == agent.identity.certificateFingerprint)
        #expect(host.addresses.first == "127.0.0.1")
        try await eventually { agent.pairings.all.count == 1 }
        #expect(try agent.pairings.all[0].get().fingerprint == phone.certificateFingerprint)

        // Now the same certificate gets a session, with the window closed.
        #expect(await agent.authority.pairingOffer == nil)
        let session = ClientSession(
            transport: QUICTransport(tls: .client(identity: phone, pinning: host.fingerprint)),
            endpoint: Endpoint(host: "127.0.0.1", port: host.port), configuration: Samples.client())
        let run = Task { await session.run() }
        _ = try await firstEvent(in: session.events) { event -> Bool? in
            if case .state(.ready) = event { true } else { nil }
        }
        await session.stop()
        #expect(try await within { await run.value } == .stopped)
        try await eventually { agent.sessions.all.count == 1 }
        await agent.listener.stop()
    }

    @Test func aWrongTokenOverQUICIsRefusedAndAnotherPhoneStaysOut() async throws {
        let agent = try await Agent()
        let phone = try EphemeralIdentityStore().loadOrCreate(commonName: "rd-client").tls
        await agent.authority.beginPairing()
        await #expect(throws: PairingError.refused(.badToken)) {
            _ = try await PairingClient.pair(
                with: agent.payload(PairingFixtures.wrongToken), identity: phone, device: PairingFixtures.device)
        }
        await agent.authority.cancelPairing()
        // No window: the handshake itself fails, which the client reports as "not pairing". On the CI runner
        // (macOS 26) the agent's hang-up after refusing the certificate sometimes never reaches the client, which
        // then times out; either way nothing is paired, which is what this test protects.
        do {
            _ = try await PairingClient.pair(
                with: agent.payload(PairingFixtures.wrongToken), identity: phone, device: PairingFixtures.device,
                timeout: .seconds(5))
            Issue.record("paired without a pairing window")
        } catch {
            let timedOutOnCI = ciSlack > 1 && error == .timedOut
            #expect(error == .refused(.notPairing) || timedOutOnCI)
        }
        #expect(await agent.authority.devices.isEmpty)
        await agent.listener.stop()
    }

    @Test func aCodeForAnotherMacIsRefusedByTheClient() async throws {
        let agent = try await Agent()
        let phone = try EphemeralIdentityStore().loadOrCreate(commonName: "rd-client").tls
        let offer = await agent.authority.beginPairing()
        var payload = agent.payload(offer.token)
        payload.fingerprint = try EphemeralIdentityStore().loadOrCreate(commonName: "rd-agent").fingerprint
        await #expect(throws: PairingError.agentIdentityMismatch) {
            _ = try await PairingClient.pair(with: payload, identity: phone, device: PairingFixtures.device)
        }
        #expect(await agent.authority.devices.isEmpty)
        await agent.listener.stop()
    }
}
