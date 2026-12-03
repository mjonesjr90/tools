import Foundation
import RDProtocol
import RDSecurity
import Synchronization
import Testing
@testable import RDTransport

@Suite struct InMemoryTransportTests {
    @Test func bidirectionalStreamCarriesBytesBothWays() async throws {
        let (client, server) = InMemoryTransport.makePair()
        let outbound = try await client.openStream(.bidirectional)
        try await outbound.send(Data("ping".utf8))
        let inbound = try await first(server.inboundStreams)
        #expect(inbound.id == outbound.id)
        #expect(!inbound.isUnidirectional)
        #expect(try await inbound.receive(atMost: 100).data == Data("ping".utf8))

        try await inbound.send(Data("pong".utf8), endOfStream: true)
        #expect(try await outbound.readToEnd(limit: 100) == Data("pong".utf8))
    }

    @Test func unidirectionalStreamIsOneWayAndEndsWithFIN() async throws {
        let (client, server) = InMemoryTransport.makePair()
        let outbound = try await server.openStream(.unidirectional)
        try await outbound.send(Data([1, 2, 3]), endOfStream: true)
        let inbound = try await first(client.inboundStreams)
        #expect(inbound.isUnidirectional)
        #expect(try await inbound.readToEnd(limit: 10) == Data([1, 2, 3]))

        await #expect(throws: TransportError.streamClosed) { try await inbound.send(Data([1])) }
        await #expect(throws: TransportError.streamClosed) { _ = try await outbound.receive(atMost: 1) }
        await #expect(throws: TransportError.streamClosed) { try await outbound.send(Data([1])) }
    }

    @Test func receiveHonoursAtMostAndReportsEndOnlyWhenDrained() async throws {
        let (client, server) = InMemoryTransport.makePair()
        let outbound = try await client.openStream(.unidirectional)
        try await outbound.send(Data([1, 2, 3, 4, 5]), endOfStream: true)
        let inbound = try await first(server.inboundStreams)
        let head = try await inbound.receive(atMost: 2)
        #expect(head.data == Data([1, 2]))
        #expect(!head.endOfStream)
        let tail = try await inbound.receive(atMost: 10)
        #expect(tail.data == Data([3, 4, 5]))
        #expect(tail.endOfStream)
    }

    @Test func readToEndEnforcesItsLimit() async throws {
        let (client, server) = InMemoryTransport.makePair()
        let outbound = try await client.openStream(.unidirectional)
        try await outbound.send(Data(repeating: 0, count: 100), endOfStream: true)
        let inbound = try await first(server.inboundStreams)
        await #expect(throws: TransportError.limitExceeded(limit: 99)) { _ = try await inbound.readToEnd(limit: 99) }
    }

    @Test func streamKindPreamble() async throws {
        let (client, server) = InMemoryTransport.makePair()
        _ = try await client.openStream(.control, direction: .bidirectional)
        let inbound = try await first(server.inboundStreams)
        #expect(try await inbound.readKindByte() == StreamKind.control.rawValue)

        let empty = try await client.openStream(.unidirectional)
        try await empty.send(Data(), endOfStream: true)
        var iterator = server.inboundStreams.makeAsyncIterator()
        let second = try #require(try await iterator.next())
        #expect(try await second.readKindByte() == nil)
    }

    @Test func streamIDsDoNotCollideBetweenSides() async throws {
        let (client, server) = InMemoryTransport.makePair()
        let a = try await client.openStream(.bidirectional)
        let b = try await server.openStream(.bidirectional)
        let c = try await client.openStream(.bidirectional)
        #expect(Set([a.id, b.id, c.id]).count == 3)
    }

    @Test func framedStreamRoundTripsFramesAndControlMessages() async throws {
        let (client, server) = InMemoryTransport.makePair()
        let outbound = FramedStream(try await client.openStream(.bidirectional))
        let ping = ControlMessage.ping(Ping(id: 1, sentAt: 2))
        try await outbound.send(ping)
        try await outbound.send(Frame(rawKind: 0xEE, payload: [1]))  // unknown kind: skipped
        try await outbound.send(try ControlCodec.encode(.bye(Bye(reason: "done"))), endOfStream: true)

        let inbound = FramedStream(try await first(server.inboundStreams))
        let received: [ControlMessage] = try await within {
            var all: [ControlMessage] = []
            for try await message in inbound.controlMessages() { all.append(message) }
            return all
        }
        #expect(received == [ping, .bye(Bye(reason: "done"))])
    }

    @Test func framedStreamFailsOnOversizedFrame() async throws {
        let (client, server) = InMemoryTransport.makePair()
        let outbound = FramedStream(try await client.openStream(.bidirectional))
        try await outbound.send(Frame(kind: .control, payload: Array(repeating: 0, count: 32)))
        let inbound = FramedStream(try await first(server.inboundStreams), maxPayloadSize: 16)
        await #expect(throws: FrameDecodingError.payloadTooLarge(32)) {
            try await within { for try await _ in inbound.frames() {} }
        }
    }

    @Test func datagramsArriveAndLossCanBeInjected() async throws {
        let sent = Mutex(0)
        let options = InMemoryTransport.Options(dropDatagram: { _ in
            sent.withLock { count in
                count += 1
                return count % 2 == 0  // drop every second datagram
            }
        })
        let (client, server) = InMemoryTransport.makePair(options: options)
        for value in UInt8(1)...4 {
            try await client.sendDatagram(Data([value]))
        }
        await client.close(.normal)
        let received: [Data] = try await within {
            var all: [Data] = []
            for await datagram in server.inboundDatagrams { all.append(datagram) }
            return all
        }
        #expect(received == [Data([1]), Data([3])])
    }

    @Test func oversizedDatagramIsRefused() async throws {
        let (client, _) = InMemoryTransport.makePair()
        let size = client.maxDatagramPayload + 1
        await #expect(throws: TransportError.datagramTooLarge(size: size, limit: client.maxDatagramPayload)) {
            try await client.sendDatagram(Data(repeating: 0, count: size))
        }
    }

    @Test func closePropagatesToThePeer() async throws {
        let (client, server) = InMemoryTransport.makePair()
        let outbound = try await client.openStream(.bidirectional)
        let inbound = try await first(server.inboundStreams)

        // A reader blocked on the stream is woken by the close.
        let blocked = Task { try await inbound.receive(atMost: 1) }
        await client.close(.normal)
        await client.close(.normal)  // idempotent

        await #expect(throws: TransportError.connectionClosed) { _ = try await within { try await blocked.value } }
        await #expect(throws: TransportError.connectionClosed) {
            try await within { for try await _ in server.inboundStreams {} }
        }
        await #expect(throws: TransportError.connectionClosed) { try await outbound.send(Data([1])) }
        await #expect(throws: TransportError.connectionClosed) { _ = try await server.openStream(.bidirectional) }
        await #expect(throws: TransportError.connectionClosed) { try await server.sendDatagram(Data([1])) }
    }

    @Test func dataSentBeforeCloseIsStillReadable() async throws {
        let (client, server) = InMemoryTransport.makePair()
        let outbound = try await client.openStream(.bidirectional)
        try await outbound.send(Data("bye".utf8))
        let inbound = try await first(server.inboundStreams)
        await client.close(.normal)
        #expect(try await inbound.receive(atMost: 10).data == Data("bye".utf8))
        await #expect(throws: TransportError.connectionClosed) { _ = try await inbound.receive(atMost: 10) }
    }

    @Test func cancellingABlockedReadReturnsPromptly() async throws {
        let (client, server) = InMemoryTransport.makePair()
        _ = try await client.openStream(.bidirectional)
        let inbound = try await first(server.inboundStreams)
        let blocked = Task { try await inbound.receive(atMost: 1) }
        try await Task.sleep(for: .milliseconds(20))
        blocked.cancel()
        await #expect(throws: CancellationError.self) { _ = try await within { try await blocked.value } }
    }

    @Test func listenAndConnect() async throws {
        let transport = InMemoryTransport()
        let listener = try await transport.listen(on: .loopback(port: 0))
        #expect(listener.port != 0)
        await #expect(throws: TransportError.self) { _ = try await transport.listen(on: .loopback(port: listener.port)) }

        let client = try await transport.connect(to: Endpoint(host: "ignored", port: listener.port))
        let server = try await first(listener.connections)
        try await client.sendDatagram(Data([9]))
        #expect(try await first(server.inboundDatagrams) == Data([9]))

        await listener.stop()
        await #expect(throws: TransportError.self) {
            _ = try await transport.connect(to: Endpoint(host: "ignored", port: listener.port))
        }
        // The port is free again.
        _ = try await transport.listen(on: .loopback(port: listener.port))
    }

    @Test func peerIdentityAndAddressComeFromTheOptions() async throws {
        let clientFingerprint = CertificateFingerprint(sha256OfDER: Data("client".utf8))
        let agentFingerprint = CertificateFingerprint(sha256OfDER: Data("agent".utf8))
        let transport = InMemoryTransport(options: .init(agentFingerprint: agentFingerprint, agentAddress: "100.64.0.1"))
        let listener = try await transport.listen(on: .loopback(port: 0))
        var iterator = listener.connections.makeAsyncIterator()

        // The transport's own options: no client certificate.
        let anonymous = try await transport.connect(to: Endpoint(host: "ignored", port: listener.port))
        let first = try #require(try await iterator.next())
        #expect(anonymous.peerFingerprint == agentFingerprint)
        #expect(anonymous.remoteAddress == "100.64.0.1")
        #expect(first.peerFingerprint == nil)
        #expect(first.remoteAddress == nil)

        // A second client of the same listener, with its own certificate and address.
        let peer = transport.with(
            .init(clientFingerprint: clientFingerprint, agentFingerprint: agentFingerprint, clientAddress: "100.64.0.2"))
        _ = try await peer.connect(to: Endpoint(host: "ignored", port: listener.port))
        let second = try #require(try await iterator.next())
        #expect(second.peerFingerprint == clientFingerprint)
        #expect(second.remoteAddress == "100.64.0.2")
        await listener.stop()
    }
}
