import Foundation
import RDProtocol
import RDSecurity
import RDTransport
import Synchronization
import Testing
@testable import RDSession

/// Fails `connect` for chosen ports the way a real transport would, and passes the rest on.
struct FailingTransport: Transport {
    let base: any Transport
    let failures: [UInt16: TransportError]
    let attempts = Outcomes<Endpoint>()

    func connect(to endpoint: Endpoint) async throws -> any TransportConnection {
        attempts.append(endpoint)
        if let failure = failures[endpoint.port] { throw failure }
        return try await base.connect(to: endpoint)
    }

    func listen(on binding: ListenerBinding) async throws -> any TransportListener {
        try await base.listen(on: binding)
    }
}

@Suite struct ClientEndpointTests {
    @Test func triesEndpointsInOrderUntilOneConnects() async throws {
        let transport = InMemoryTransport()
        let harness = try await Harness.start(listenOn: transport)
        let endpoints = [
            Endpoint(host: "100.64.0.1", port: 1), Endpoint(host: "test-mac.example.ts.net", port: harness.endpoint.port),
            Endpoint(host: "never-tried.example", port: 2),
        ]
        let counting = FailingTransport(base: transport, failures: [:])
        let client = ClientSession(transport: counting, endpoints: endpoints, configuration: Samples.client())
        let run = Task { await client.run() }
        _ = try await firstEvent(in: client.events) { event -> Bool? in
            if case .state(.ready) = event { true } else { nil }
        }
        #expect(await client.connectedEndpoint == endpoints[1])
        #expect(counting.attempts.all == Array(endpoints.prefix(2)))
        await client.stop()
        #expect(try await within { await run.value } == .stopped)
        _ = try await within { try await harness.agentResult.value }
    }

    @Test func whenNoEndpointConnectsTheLastFailureIsReported() async throws {
        let client = ClientSession(
            transport: InMemoryTransport(), endpoints: [Endpoint(host: "a", port: 1), Endpoint(host: "b", port: 2)],
            configuration: Samples.client())
        let outcome = try await within { await client.run() }
        guard case .connectFailed(let message) = outcome else {
            Issue.record("expected connectFailed")
            return
        }
        #expect(message.contains("port 2"))
        #expect(await client.connectedEndpoint == nil)

        let none = ClientSession(transport: InMemoryTransport(), endpoints: [], configuration: Samples.client())
        #expect(try await within { await none.run() } == .connectFailed("no endpoint"))
    }

    @Test func aWrongCertificateAtTheAddressIsAnIdentityMismatch() async throws {
        let transport = InMemoryTransport()
        let harness = try await Harness.start(listenOn: transport)
        let port = harness.endpoint.port

        // Everywhere: mismatch. Mismatch at the address and nothing at the name: still a mismatch.
        let cases: [[UInt16: TransportError]] = [
            [1: .peerNotTrusted, 2: .peerNotTrusted], [1: .peerNotTrusted, 2: .connectFailed("unreachable")],
        ]
        for failures in cases {
            let client = ClientSession(
                transport: FailingTransport(base: transport, failures: failures),
                endpoints: [Endpoint(host: "a", port: 1), Endpoint(host: "b", port: 2)], configuration: Samples.client())
            #expect(try await within { await client.run() } == .agentIdentityMismatch)
        }

        // Somebody else at the old address, the right Mac behind the name: connect there.
        let client = ClientSession(
            transport: FailingTransport(base: transport, failures: [1: .peerNotTrusted]),
            endpoints: [Endpoint(host: "a", port: 1), Endpoint(host: "b", port: port)], configuration: Samples.client())
        let run = Task { await client.run() }
        _ = try await firstEvent(in: client.events) { event -> Bool? in
            if case .state(.ready) = event { true } else { nil }
        }
        await client.stop()
        #expect(try await within { await run.value } == .stopped)
    }

    @Test func aTransportThatSeesTheRefusalReportsNotPaired() async throws {
        let transport = FailingTransport(base: InMemoryTransport(), failures: [1: .rejectedByPeer])
        let client = ClientSession(
            transport: transport, endpoints: [Endpoint(host: "a", port: 1), Endpoint(host: "b", port: 2)],
            configuration: Samples.client())
        #expect(try await within { await client.run() } == .notPaired)
        // The other endpoint is the same Mac: no point asking again.
        #expect(transport.attempts.all.count == 1)
    }
}

@Suite struct NotPairedTests {
    /// An agent that accepts a connection and closes it after `delay`, without a word.
    static func silentAgent(closingAfter delay: Duration) async throws -> (transport: InMemoryTransport, endpoint: Endpoint) {
        let transport = InMemoryTransport()
        let listener = try await transport.listen(on: .loopback(port: 0))
        _ = Task {
            for try await connection in listener.connections {
                try await Task.sleep(for: delay)
                await connection.close(.unauthorized)
            }
        }
        return (transport, Endpoint(host: "ignored", port: listener.port))
    }

    @Test func aConnectionClosedAtOnceMeansNotPaired() async throws {
        let agent = try await Self.silentAgent(closingAfter: .zero)
        let client = ClientSession(transport: agent.transport, endpoint: agent.endpoint, configuration: Samples.client())
        var states: [ClientSession.State] = []
        let events = client.events
        let collector = Task {
            var seen: [ClientSession.State] = []
            for await event in events {
                if case .state(let state) = event { seen.append(state) }
            }
            return seen
        }
        #expect(try await within { await client.run() } == .notPaired)
        states = try await within { await collector.value }
        // Never "ready": the UI must not have shown a connection.
        #expect(states.last == .ended(.notPaired))
        #expect(!states.contains { if case .ready = $0 { true } else { false } })
    }

    @Test func aLaterSilentCloseIsJustALostConnection() async throws {
        let agent = try await Self.silentAgent(closingAfter: .milliseconds(250))
        var configuration = Samples.client()
        configuration.refusalWindow = .milliseconds(50)
        let client = ClientSession(transport: agent.transport, endpoint: agent.endpoint, configuration: configuration)
        #expect(try await within { await client.run() } == .connectionLost)
    }

    @Test func aRefusalWithAMessageIsNotMistakenForNotPaired() async throws {
        let transport = InMemoryTransport()
        let harness = try await Harness.start(listenOn: transport, busy: true)
        let client = ClientSession(transport: transport, endpoint: harness.endpoint, configuration: Samples.client())
        let outcome = try await within { await client.run() }
        guard case .rejected(let reject) = outcome else {
            Issue.record("expected a rejection")
            return
        }
        #expect(reject.code == .busy)
    }

    @Test func revokingALiveSessionEndsItAsNotPaired() async throws {
        let transport = InMemoryTransport()
        let harness = try await Harness.start(listenOn: transport)
        let client = ClientSession(transport: transport, endpoint: harness.endpoint, configuration: Samples.client())
        let run = Task { await client.run() }
        _ = try await firstEvent(in: client.events) { event -> Bool? in
            if case .state(.ready) = event { true } else { nil }
        }
        let agent = try await within { try await harness.agent.value }
        await agent.stop(reason: Bye.revoked, code: .unauthorized)
        let revokedReason = try await within { await run.value }
        #expect(revokedReason == .notPaired)
        #expect(try await within { try await harness.agentResult.value } == .stopped)
    }

    @Test func anOrdinaryGoodbyeIsStillAGoodbye() async throws {
        let transport = InMemoryTransport()
        let harness = try await Harness.start(listenOn: transport)
        let client = ClientSession(transport: transport, endpoint: harness.endpoint, configuration: Samples.client())
        let run = Task { await client.run() }
        _ = try await firstEvent(in: client.events) { event -> Bool? in
            if case .state(.ready) = event { true } else { nil }
        }
        let agent = try await within { try await harness.agent.value }
        await agent.stop(reason: "listening turned off")
        let reason = try await within { await run.value }
        #expect(reason == .peerSaidBye("listening turned off"))
    }
}

/// Revocation and wrong pins over real QUIC and TLS.
@Suite struct QUICPairedSessionTests {
    @Test func revokeClosesTheLiveSessionAndKeepsTheDeviceOut() async throws {
        let agentIdentity = try EphemeralIdentityStore().loadOrCreate(commonName: "rd-agent").tls
        let phone = try EphemeralIdentityStore().loadOrCreate(commonName: "rd-client").tls
        let authority = try PairingAuthority(store: InMemoryPairedDeviceStore())
        let offer = await authority.beginPairing()
        _ = await authority.redeem(
            offer.token, fingerprint: phone.certificateFingerprint, name: "Test iPhone", model: "m", node: nil)

        let listener = try await QUICTransport(tls: .agent(identity: agentIdentity, authority: authority))
            .listen(on: .loopback(port: 0))
        let live = Outcomes<AgentSession>()
        let admission = AgentAdmission(authority: authority, whois: nil, policy: .loopback)
        _ = Task {
            for try await connection in listener.connections {
                Task {
                    guard case .session = await admission.admit(connection) else {
                        await connection.close(.unauthorized)
                        return
                    }
                    let session = AgentSession(connection: connection, configuration: Samples.agent())
                    live.append(session)
                    _ = await session.run()
                }
            }
        }
        let endpoint = Endpoint(host: "127.0.0.1", port: listener.port)
        func connect() -> ClientSession {
            ClientSession(
                transport: QUICTransport(tls: .client(identity: phone, pinning: agentIdentity.certificateFingerprint)),
                endpoint: endpoint, configuration: Samples.client())
        }

        let session = connect()
        let run = Task { await session.run() }
        _ = try await firstEvent(in: session.events) { event -> Bool? in
            if case .state(.ready) = event { true } else { nil }
        }

        // What the app does on Revoke: take the device off the list, then end its session.
        try await authority.revoke(phone.certificateFingerprint)
        try await eventually { live.all.count == 1 }
        await live.all[0].stop(reason: Bye.revoked, code: .unauthorized)
        let reason = try await within { await run.value }
        // Over QUIC the goodbye can lose the race with the close.
        #expect(reason == .notPaired || reason == .connectionLost)

        // And it cannot come back: its certificate now fails TLS, which the client reads as "not paired".
        let again = connect()
        #expect(try await within { await again.run() } == .notPaired)
        #expect(live.all.count == 1)
        await listener.stop()
    }

    @Test func aDifferentAgentCertificateIsAnIdentityMismatch() async throws {
        let agentIdentity = try EphemeralIdentityStore().loadOrCreate(commonName: "rd-agent").tls
        let phone = try EphemeralIdentityStore().loadOrCreate(commonName: "rd-client").tls
        let authority = try PairingAuthority(store: InMemoryPairedDeviceStore())
        let listener = try await QUICTransport(tls: .agent(identity: agentIdentity, authority: authority))
            .listen(on: .loopback(port: 0))
        let pairedWith = try EphemeralIdentityStore().loadOrCreate(commonName: "rd-agent").fingerprint
        let client = ClientSession(
            transport: QUICTransport(tls: .client(identity: phone, pinning: pairedWith)),
            endpoint: Endpoint(host: "127.0.0.1", port: listener.port), configuration: Samples.client())
        #expect(try await within { await client.run() } == .agentIdentityMismatch)
        await listener.stop()
    }
}
