import Foundation
import RDSecurity
import Synchronization
import Testing
@testable import RDTransport

/// A transport whose listeners a test controls: which addresses can be bound, and what arrives.
final class ScriptedTransport: Transport {
    final class Listener: TransportListener {
        let address: String
        let port: UInt16
        let connections: AsyncThrowingStream<any TransportConnection, any Error>
        let refusedHandshakes: AsyncStream<String?>
        let continuation: AsyncThrowingStream<any TransportConnection, any Error>.Continuation
        let refusals: AsyncStream<String?>.Continuation
        private let stoppedFlag = Atomic<Bool>(false)
        var isStopped: Bool { stoppedFlag.load(ordering: .relaxed) }

        init(address: String, port: UInt16) {
            self.address = address
            self.port = port
            (connections, continuation) = AsyncThrowingStream.makeStream()
            (refusedHandshakes, refusals) = AsyncStream.makeStream()
        }

        func stop() async {
            stoppedFlag.store(true, ordering: .relaxed)
            continuation.finish()
            refusals.finish()
        }
    }

    private struct State {
        var bindings: [ListenerBinding] = []
        var listeners: [Listener] = []
        var unbindable: Set<String> = []
    }
    private let state = Mutex(State())

    var bindings: [ListenerBinding] { state.withLock { $0.bindings } }
    var live: [Listener] { state.withLock { $0.listeners.filter { !$0.isStopped } } }
    func setUnbindable(_ addresses: Set<String>) { state.withLock { $0.unbindable = addresses } }

    func connect(to endpoint: Endpoint) async throws -> any TransportConnection {
        throw TransportError.connectFailed("not used")
    }

    func listen(on binding: ListenerBinding) async throws -> any TransportListener {
        try state.withLock { state in
            state.bindings.append(binding)
            guard case .address(let address, let port) = binding else {
                throw TransportError.listenFailed("only specific addresses are expected")
            }
            if state.unbindable.contains(address) { throw TransportError.listenFailed("Can't assign requested address") }
            let listener = Listener(address: address, port: port)
            state.listeners.append(listener)
            return listener
        }
    }
}

final class AddressBook: Sendable {
    private let addresses = Mutex<[String]>([])
    func set(_ new: [String]) { addresses.withLock { $0 = new } }
    var current: [String] { addresses.withLock { $0 } }
}

@Suite struct ListenerSupervisorTests {
    static let v4 = "100.101.102.103"
    static let v6 = "fd7a:115c:a1e0::1234"

    struct Rig {
        let transport = ScriptedTransport()
        let book = AddressBook()
        let supervisor: ListenerSupervisor

        init(addresses: [String]) {
            book.set(addresses)
            let book = book
            // A long poll interval: the tests drive every pass themselves with `refresh()`.
            supervisor = ListenerSupervisor(transport: transport, port: 7300, addresses: { book.current }, pollInterval: .seconds(3600))
        }

        func started() async -> Rig {
            await supervisor.start()
            await supervisor.refresh()
            return self
        }
    }

    @Test func waitsUntilThereIsAnAddressThenListensThere() async throws {
        let rig = await Rig(addresses: []).started()
        #expect(await rig.supervisor.state == .waitingForTailscale)
        #expect(rig.transport.bindings.isEmpty)

        rig.book.set([Self.v4, Self.v6])
        await rig.supervisor.refresh()
        #expect(await rig.supervisor.state == .listening(addresses: [Self.v4, Self.v6], port: 7300))
        #expect(rig.transport.bindings == [.address(Self.v4, port: 7300), .address(Self.v6, port: 7300)])

        // Nothing changes while the addresses stay the same.
        await rig.supervisor.refresh()
        #expect(rig.transport.bindings.count == 2)
        await rig.supervisor.stop()
    }

    @Test func rebindsWhenTheAddressChangesAndWaitsWhenItGoes() async throws {
        let rig = await Rig(addresses: [Self.v4]).started()
        let old = try #require(rig.transport.live.first)

        rig.book.set(["100.99.1.2"])
        await rig.supervisor.refresh()
        #expect(old.isStopped)
        #expect(rig.transport.live.map(\.address) == ["100.99.1.2"])
        #expect(await rig.supervisor.state == .listening(addresses: ["100.99.1.2"], port: 7300))

        rig.book.set([])
        await rig.supervisor.refresh()
        #expect(rig.transport.live.isEmpty)
        #expect(await rig.supervisor.state == .waitingForTailscale)
        await rig.supervisor.stop()
    }

    @Test func neverBindsToEveryInterface() async throws {
        let rig = await Rig(addresses: [Self.v4]).started()
        rig.transport.setUnbindable([Self.v4])
        rig.book.set([])
        await rig.supervisor.refresh()
        rig.book.set([Self.v4])
        await rig.supervisor.refresh()
        // The address exists but cannot be bound: a failure that is retried, not a wider bind.
        guard case .failed(let message) = await rig.supervisor.state else {
            Issue.record("expected failed, got \(await rig.supervisor.state)")
            return
        }
        #expect(message.contains(Self.v4))
        rig.transport.setUnbindable([])
        await rig.supervisor.refresh()
        #expect(await rig.supervisor.state == .listening(addresses: [Self.v4], port: 7300))
        await rig.supervisor.stop()
        for binding in rig.transport.bindings {
            guard case .address = binding else {
                Issue.record("bound to \(binding)")
                continue
            }
        }
    }

    @Test func oneAddressFailingDoesNotStopTheOther() async throws {
        let rig = Rig(addresses: [Self.v4, Self.v6])
        rig.transport.setUnbindable([Self.v6])
        _ = await rig.started()
        #expect(await rig.supervisor.state == .listening(addresses: [Self.v4], port: 7300))
        await rig.supervisor.stop()
    }

    @Test func forwardsConnectionsAndRefusalsFromEveryListener() async throws {
        let rig = await Rig(addresses: [Self.v4, Self.v6]).started()
        let listeners = rig.transport.live
        #expect(listeners.count == 2)
        for listener in listeners {
            listener.continuation.yield(InMemoryTransport.makePair().server)
            listener.refusals.yield(listener.address)
        }
        let connections = rig.supervisor.connections
        let refusals = rig.supervisor.refusedHandshakes
        let received = try await within {
            var count = 0
            for await _ in connections {
                count += 1
                if count == 2 { break }
            }
            return count
        }
        #expect(received == 2)
        let refused = try await within {
            var seen: Set<String> = []
            for await address in refusals {
                if let address { seen.insert(address) }
                if seen.count == 2 { break }
            }
            return seen
        }
        #expect(refused == [Self.v4, Self.v6])
        await rig.supervisor.stop()
    }

    @Test func aListenerThatDiesIsReplaced() async throws {
        let rig = await Rig(addresses: [Self.v4]).started()
        let first = try #require(rig.transport.live.first)
        first.continuation.finish(throwing: TransportError.listenFailed("interface went away"))
        let transport = rig.transport
        try await within {
            while transport.bindings.count < 2 { try await Task.sleep(for: .milliseconds(2)) }
        }
        #expect(await rig.supervisor.state == .listening(addresses: [Self.v4], port: 7300))
        await rig.supervisor.stop()
    }

    @Test func stopStopsEverythingAndStartWorksAgain() async throws {
        let rig = await Rig(addresses: [Self.v4]).started()
        await rig.supervisor.stop()
        #expect(await rig.supervisor.state == .stopped)
        #expect(rig.transport.live.isEmpty)
        // Refresh does nothing while stopped.
        await rig.supervisor.refresh()
        #expect(rig.transport.bindings.count == 1)

        _ = await rig.started()
        #expect(await rig.supervisor.state == .listening(addresses: [Self.v4], port: 7300))
        await rig.supervisor.stop()
    }

    @Test func statesArePublishedInOrder() async throws {
        let rig = Rig(addresses: [])
        let states = rig.supervisor.states
        let collector = Task {
            var seen: [ListenerSupervisor.State] = []
            for await state in states {
                seen.append(state)
                if seen.count == 4 { break }
            }
            return seen
        }
        _ = await rig.started()
        rig.book.set([Self.v4])
        await rig.supervisor.refresh()
        await rig.supervisor.stop()
        let seen = try await within { await collector.value }
        #expect(seen == [.stopped, .waitingForTailscale, .listening(addresses: [Self.v4], port: 7300), .stopped])
    }

    @Test func pollsWithoutBeingAsked() async throws {
        let transport = ScriptedTransport()
        let book = AddressBook()
        let supervisor = ListenerSupervisor(
            transport: transport, port: 7300, addresses: { book.current }, pollInterval: .milliseconds(10))
        await supervisor.start()
        book.set([Self.v4])
        try await within {
            while await supervisor.state != .listening(addresses: [Self.v4], port: 7300) {
                try await Task.sleep(for: .milliseconds(2))
            }
        }
        await supervisor.stop()
    }

    /// The real thing on loopback: QUIC bound to one address accepts there.
    @Test func bindsARealQUICListenerToASpecificAddress() async throws {
        let identity = try Fixture.identity()
        let supervisor = ListenerSupervisor(
            transport: QUICTransport(tls: TLSConfiguration(identity: identity, verifier: PinnedPeerVerifier(fingerprints: []))),
            port: 0, addresses: { ["127.0.0.1"] }, pollInterval: .seconds(3600))
        await supervisor.start()
        await supervisor.refresh()
        guard case .listening(let addresses, let port) = await supervisor.state else {
            Issue.record("not listening: \(await supervisor.state)")
            return
        }
        #expect(addresses == ["127.0.0.1"])
        #expect(port != 0)
        await supervisor.stop()
        #expect(await supervisor.state == .stopped)
    }
}
