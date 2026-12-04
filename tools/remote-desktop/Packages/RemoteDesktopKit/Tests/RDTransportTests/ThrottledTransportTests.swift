import Foundation
import RDProtocol
import Testing
@testable import RDTransport

@Suite struct ThrottledTransportTests {
    /// A listener side that sends through `link`, and the plain client it talks to.
    static func pair(_ link: ThrottledTransport.Link) async throws -> (
        throttled: ThrottledTransport, sender: any TransportConnection, receiver: any TransportConnection,
        listener: any TransportListener
    ) {
        let memory = InMemoryTransport()
        let throttled = ThrottledTransport(memory, link: link)
        let listener = try await throttled.listen(on: .loopback(port: 0))
        let receiver = try await memory.connect(to: Endpoint(host: "127.0.0.1", port: listener.port))
        let sender = try await first(listener.connections)
        return (throttled, sender, receiver, listener)
    }

    static func elapsed(_ operation: () async throws -> Void) async rethrows -> Duration {
        let clock = ContinuousClock()
        let start = clock.now
        try await operation()
        return clock.now - start
    }

    @Test func aSendReturnsOnlyAsFastAsTheLinkDrains() async throws {
        // 400 kB/s: 200 kB take half a second, whether in one piece or in twenty over several streams.
        let link = try await Self.pair(.init(bytesPerSecond: 400_000))
        let whole = try await Self.elapsed {
            let stream = try await link.sender.openStream(.unidirectional)
            try await stream.send(Data(repeating: 1, count: 200_000), endOfStream: true)
        }
        #expect(whole >= .milliseconds(450))
        #expect(whole <= .milliseconds(550) * ciSlack)

        let pieces = try await Self.elapsed {
            try await withThrowingTaskGroup(of: Void.self) { group in
                for _ in 0..<4 {
                    let stream = try await link.sender.openStream(.unidirectional)
                    group.addTask {
                        for _ in 0..<5 { try await stream.send(Data(repeating: 2, count: 10_000)) }
                        try await stream.send(Data(), endOfStream: true)
                    }
                }
                try await group.waitForAll()
            }
        }
        // All streams of a connection share the link.
        #expect(pieces >= .milliseconds(450))
        #expect(pieces <= .milliseconds(550) * ciSlack)

        // Everything arrives, whole.
        var received = 0
        for _ in 0..<5 {
            let stream = try await first(link.receiver.inboundStreams)
            received += try await within { try await stream.readToEnd(limit: 1_000_000) }.count
        }
        #expect(received == 400_000)
        await link.sender.close(.normal)
        await link.listener.stop()
    }

    @Test func onlyTheWrappedSideIsShaped() async throws {
        let link = try await Self.pair(.init(bytesPerSecond: 50_000))
        let time = try await Self.elapsed {
            let stream = try await link.receiver.openStream(.unidirectional)
            try await stream.send(Data(repeating: 1, count: 500_000), endOfStream: true)
        }
        #expect(time < .milliseconds(300) * ciSlack)
        await link.sender.close(.normal)
        await link.listener.stop()
    }

    @Test func latencyDelaysArrivalButNotTheSenderAndKeepsTheOrder() async throws {
        let link = try await Self.pair(.init(latency: .milliseconds(150), jitter: .milliseconds(60)))
        let stream = try await link.sender.openStream(.bidirectional)
        let clock = ContinuousClock()
        let start = clock.now
        let sending = try await Self.elapsed {
            for index in 0..<50 { try await stream.send(Data([UInt8(index)])) }
            try await stream.send(Data(), endOfStream: true)
        }
        #expect(sending < .milliseconds(100) * ciSlack)
        let inbound = try await first(link.receiver.inboundStreams)
        let data = try await within { try await inbound.readToEnd(limit: 1000) }
        #expect(clock.now - start >= .milliseconds(150))
        #expect(Array(data) == (0..<50).map { UInt8($0) })

        // The other direction of the same stream is the peer's sending: not delayed.
        let reply = try await Self.elapsed {
            try await inbound.send(Data([9]), endOfStream: true)
            _ = try await within { try await stream.readToEnd(limit: 10) }
        }
        #expect(reply < .milliseconds(100) * ciSlack)
        await link.sender.close(.normal)
        await link.listener.stop()
    }

    @Test func theLinkCanChangeWhileConnected() async throws {
        let link = try await Self.pair(.init(bytesPerSecond: 100_000))
        let stream = try await link.sender.openStream(.unidirectional)
        let slow = try await Self.elapsed { try await stream.send(Data(repeating: 1, count: 30_000)) }
        #expect(slow >= .milliseconds(270))
        link.throttled.link = .unlimited
        #expect(link.throttled.link == .unlimited)
        let fast = try await Self.elapsed { try await stream.send(Data(repeating: 1, count: 3_000_000)) }
        #expect(fast < .milliseconds(200) * ciSlack)
        await link.sender.close(.normal)
        await link.listener.stop()
    }

    @Test func aClosedConnectionFailsTheSend() async throws {
        let link = try await Self.pair(.init(bytesPerSecond: 1_000_000))
        let stream = try await link.sender.openStream(.unidirectional)
        await link.receiver.close(.normal)
        await #expect(throws: TransportError.self) { try await stream.send(Data(repeating: 1, count: 1000)) }
        await link.listener.stop()
    }

    @Test func theRestOfTheConnectionPassesThrough() async throws {
        let options = InMemoryTransport.Options(clientAddress: "100.64.0.9")
        let memory = InMemoryTransport(options: options)
        let throttled = ThrottledTransport(memory, link: .relay)
        let listener = try await throttled.listen(on: .loopback(port: 0))
        #expect(listener.port != 0)
        // Connecting through the wrapper shapes the client's side instead.
        let client = try await throttled.connect(to: Endpoint(host: "127.0.0.1", port: listener.port))
        let server = try await first(listener.connections)
        #expect(server.remoteAddress == "100.64.0.9")
        #expect(server.maxDatagramPayload == defaultMaxDatagramPayload)
        try await client.sendDatagram(Data([1, 2, 3]))
        #expect(try await first(server.inboundDatagrams) == Data([1, 2, 3]))
        #expect(await server.report() == nil)
        await client.close(.normal)
        await listener.stop()
    }

    @Test func inMemoryTransportCanBeSlowByItself() async throws {
        let transport = InMemoryTransport(options: .init(bytesPerSecond: 200_000, latency: .milliseconds(50)))
        let listener = try await transport.listen(on: .loopback(port: 0))
        let client = try await transport.connect(to: Endpoint(host: "127.0.0.1", port: listener.port))
        let server = try await first(listener.connections)
        for sender in [client, server] {
            let time = try await Self.elapsed {
                let stream = try await sender.openStream(.unidirectional)
                try await stream.send(Data(repeating: 1, count: 50_000), endOfStream: true)
            }
            #expect(time >= .milliseconds(225))
            #expect(time <= .milliseconds(275) * ciSlack)
        }
        let inbound = try await first(server.inboundStreams)
        #expect(try await within { try await inbound.readToEnd(limit: 100_000) }.count == 50_000)
        await client.close(.normal)
        await listener.stop()
    }
}
