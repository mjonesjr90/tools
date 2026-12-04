import Foundation
import RDProtocol
@_spi(Insecure) import RDSecurity
import Synchronization
import Testing
@testable import RDTransport

/// Records the chain it was shown, and answers as told.
final class RecordingVerifier: PeerVerifier {
    private let seen = Mutex<[CertificateFingerprint]>([])
    let accept: Bool

    init(accept: Bool) { self.accept = accept }

    var fingerprints: [CertificateFingerprint] { seen.withLock { $0 } }

    func verify(certificateChain: [Data]) async -> Bool {
        seen.withLock { $0 = certificateChain.map(CertificateFingerprint.init(sha256OfDER:)) }
        return accept
    }
}

/// Real QUIC over 127.0.0.1 on an ephemeral port. Every wait is bounded by `within`.
@Suite struct QUICLoopbackTests {
    struct Loopback {
        let listener: any TransportListener
        let client: any TransportConnection
        let server: any TransportConnection
        let identity: TLSIdentity

        func tearDown() async {
            await client.close(.normal)
            await server.close(.normal)
            await listener.stop()
        }
    }

    static func makeLoopback(
        clientOptions: QUICOptions = QUICOptions(), clientVerifier: any PeerVerifier = InsecureAcceptAnyPeer()
    ) async throws -> Loopback {
        let identity = try Fixture.identity()
        let listener = try await QUICTransport(tls: .insecure(identity: identity)).listen(on: .loopback(port: 0))
        let client = try await QUICTransport(tls: TLSConfiguration(verifier: clientVerifier), options: clientOptions)
            .connect(to: Endpoint(host: "127.0.0.1", port: listener.port))
        let server = try await first(listener.connections)
        return Loopback(listener: listener, client: client, server: server, identity: identity)
    }

    @Test func listensOnAnEphemeralLoopbackPort() async throws {
        let listener = try await QUICTransport(tls: .insecure(identity: try Fixture.identity())).listen(on: .loopback(port: 0))
        #expect(listener.port != 0)
        await listener.stop()
    }

    @Test func listeningWithoutAnIdentityFails() async {
        await #expect(throws: TransportError.missingIdentity) {
            _ = try await QUICTransport(tls: .insecure()).listen(on: .loopback(port: 0))
        }
    }

    @Test func bidirectionalEcho() async throws {
        let loopback = try await Self.makeLoopback()
        let server = loopback.server
        let echo = Task {
            var iterator = server.inboundStreams.makeAsyncIterator()
            while let stream = try await iterator.next() {
                let data = try await stream.readToEnd(limit: 1 << 20)
                try await stream.send(data, endOfStream: true)
                return
            }
        }
        let stream = try await loopback.client.openStream(.bidirectional)
        #expect(!stream.isUnidirectional)
        try await stream.send(Data("hello over quic".utf8), endOfStream: true)
        let reply = try await within { try await stream.readToEnd(limit: 1 << 20) }
        #expect(reply == Data("hello over quic".utf8))
        try await within { try await echo.value }
        await loopback.tearDown()
    }

    @Test func clientSeesTheAgentsCertificateFingerprint() async throws {
        let loopback = try await Self.makeLoopback()
        #expect(loopback.client.peerFingerprint == loopback.identity.certificateFingerprint)
        // This client presents no certificate.
        #expect(loopback.server.peerFingerprint == nil)
        await loopback.tearDown()
    }

    @Test func manyAgentOpenedStreamsArriveIntactDespiteALowStreamLimit() async throws {
        var options = QUICOptions()
        options.initialMaxUnidirectionalStreams = 8
        let loopback = try await Self.makeLoopback(clientOptions: options)
        let count = 500
        let size = 20_000
        let server = loopback.server
        let sender = Task {
            for index in 0..<count {
                let stream = try await server.openStream(.video, direction: .unidirectional)
                #expect(stream.isUnidirectional)
                var payload = Data(repeating: UInt8(truncatingIfNeeded: index), count: size)
                payload[0] = UInt8(index >> 8)
                payload[1] = UInt8(index & 0xFF)
                try await stream.send(payload, endOfStream: true)
            }
        }
        let client = loopback.client
        let received: Set<Int> = try await within(.seconds(30)) {
            var seen: Set<Int> = []
            for try await stream in client.inboundStreams {
                #expect(try await stream.readKindByte() == StreamKind.video.rawValue)
                let payload = try await stream.readToEnd(limit: size)
                #expect(payload.count == size)
                let index = Int(payload[0]) << 8 | Int(payload[1])
                #expect(payload.dropFirst(2).allSatisfy { $0 == UInt8(truncatingIfNeeded: index) })
                seen.insert(index)
                if seen.count == count { break }
            }
            return seen
        }
        #expect(received == Set(0..<count))
        try await within { try await sender.value }
        await loopback.tearDown()
    }

    /// M7: the viewer's clipboard is the first stream the **client** opens unidirectionally. A
    /// full-size transfer (8 MiB, four times the per-stream window) written in 16 KiB pieces, as
    /// `ClipboardChannel` does, arrives whole, beside a second, small one.
    @Test func aClientOpenedUnidirectionalStreamCarriesAFullSizeClipboard() async throws {
        let loopback = try await Self.makeLoopback()
        let size = 8 << 20
        let client = loopback.client
        let sender = Task {
            let big = try await client.openStream(.clipboard, direction: .unidirectional)
            #expect(big.isUnidirectional)
            var offset = 0
            while offset < size {
                let end = min(offset + 16 * 1024, size)
                let piece = Data((offset..<end).map { UInt8(truncatingIfNeeded: $0 / 251) })
                try await big.send(piece, endOfStream: end == size)
                offset = end
            }
            let small = try await client.openStream(.clipboard, direction: .unidirectional)
            try await small.send(Data("small".utf8), endOfStream: true)
        }
        let server = loopback.server
        let sizes: [Int] = try await within(.seconds(30) * ciSlack) {
            var sizes: [Int] = []
            for try await stream in server.inboundStreams {
                #expect(stream.isUnidirectional)
                #expect(try await stream.readKindByte() == StreamKind.clipboard.rawValue)
                let payload = try await stream.readToEnd(limit: size)
                if payload.count == size {
                    #expect(payload[0] == 0 && payload[size - 1] == UInt8(truncatingIfNeeded: (size - 1) / 251))
                    #expect(payload[5_000_000] == UInt8(truncatingIfNeeded: 5_000_000 / 251))
                } else {
                    #expect(payload == Data("small".utf8))
                }
                sizes.append(payload.count)
                if sizes.count == 2 { break }
            }
            return sizes
        }
        #expect(sizes.sorted() == [5, size])
        try await within { try await sender.value }
        await loopback.tearDown()
    }

    @Test func datagramEcho() async throws {
        let loopback = try await Self.makeLoopback()
        let server = loopback.server
        let echo = Task {
            for await datagram in server.inboundDatagrams {
                try await server.sendDatagram(datagram)
                return
            }
        }
        let payload = Data((0..<1000).map { UInt8(truncatingIfNeeded: $0) })
        let client = loopback.client
        // Datagrams are unreliable, so resend until the echo arrives.
        let resender = Task {
            while !Task.isCancelled {
                try await client.sendDatagram(payload)
                try await Task.sleep(for: .milliseconds(100))
            }
        }
        let reply = try await first(client.inboundDatagrams)
        resender.cancel()
        #expect(reply == payload)
        try await within { try await echo.value }
        await loopback.tearDown()
    }

    @Test func oversizedDatagramIsRefusedBeforeItReachesTheStack() async throws {
        let loopback = try await Self.makeLoopback()
        let limit = loopback.client.maxDatagramPayload
        #expect(limit == defaultMaxDatagramPayload)
        await #expect(throws: TransportError.datagramTooLarge(size: limit + 1, limit: limit)) {
            try await loopback.client.sendDatagram(Data(repeating: 0, count: limit + 1))
        }
        await loopback.tearDown()
    }

    @Test func verifierSeesTheChainAndCanRejectIt() async throws {
        let accepting = RecordingVerifier(accept: true)
        let loopback = try await Self.makeLoopback(clientVerifier: accepting)
        #expect(accepting.fingerprints == [loopback.identity.certificateFingerprint])

        let rejecting = RecordingVerifier(accept: false)
        var options = QUICOptions()
        options.connectTimeout = .seconds(3)
        let port = loopback.listener.port
        var failure: TransportError?
        do {
            _ = try await QUICTransport(tls: TLSConfiguration(verifier: rejecting), options: options)
                .connect(to: Endpoint(host: "127.0.0.1", port: port))
        } catch let error as TransportError {
            failure = error
        }
        // Refused by the verifier, reported as such rather than left to time out.
        #expect(failure == .peerNotTrusted)
        #expect(rejecting.fingerprints == [loopback.identity.certificateFingerprint])
        await loopback.tearDown()
    }

    /// Settles the `dataTransferReport()` assumption (docs/M4-DESIGN.md §4.1, §15): the call
    /// works on a QUIC connection, returns at once and can be repeated. It reports a round-trip
    /// time or nothing (on loopback the time rounds to 0, which is reported as nothing), and
    /// never a retransmit share.
    @Test func theTransportReportIsPromptRepeatableAndPlausible() async throws {
        let loopback = try await Self.makeLoopback()
        for connection in [loopback.server, loopback.client] {
            for round in 0..<5 {
                // Traffic in between, so the stack has round trips to measure.
                let stream = try await loopback.server.openStream(.unidirectional)
                try await stream.send(Data(repeating: UInt8(round), count: 100_000), endOfStream: true)
                let inbound = try await first(loopback.client.inboundStreams)
                _ = try await within { try await inbound.readToEnd(limit: 200_000) }

                let clock = ContinuousClock()
                let start = clock.now
                let report = try await within(.seconds(2) * ciSlack) { await connection.report() }
                #expect(clock.now - start < .milliseconds(250) * ciSlack)
                if let report {
                    let rtt = try #require(report.smoothedRttMs)
                    #expect(rtt > 0 && rtt < 1000)
                    #expect(report.retransmitFraction == nil)
                }
            }
        }
        await loopback.tearDown()
        // A closed connection reports nothing, and does not hang.
        let server = loopback.server
        #expect(try await within(.seconds(2) * ciSlack) { await server.report() } == nil)
    }

    @Test func clientCloseIsObservedByTheAgent() async throws {
        let loopback = try await Self.makeLoopback()
        let server = loopback.server
        let observer = Task {
            do {
                for try await stream in server.inboundStreams { _ = try? await stream.readToEnd(limit: 16) }
                return "finished"
            } catch {
                return "threw"
            }
        }
        await loopback.client.close(.normal)
        let outcome = try await within { await observer.value }
        #expect(outcome == "threw")
        await #expect(throws: TransportError.connectionClosed) { _ = try await loopback.client.openStream(.bidirectional) }
        await loopback.tearDown()
    }

    @Test func agentCloseIsObservedByTheClient() async throws {
        let loopback = try await Self.makeLoopback()
        let client = loopback.client
        let control = try await client.openStream(.bidirectional)
        try await control.send(Data([1]))
        let reader = Task { try await control.receive(atMost: 16) }
        let observer = Task {
            do {
                for try await _ in client.inboundStreams {}
                return "finished"
            } catch {
                return "threw"
            }
        }
        try await Task.sleep(for: .milliseconds(50))
        await loopback.server.close(.busy)
        #expect(try await within { await observer.value } == "threw")
        await #expect(throws: (any Error).self) { _ = try await within { try await reader.value } }
        await loopback.tearDown()
    }

    @Test func connectingToAClosedPortFailsWithinTheTimeout() async throws {
        // Grab a free port, then release it.
        let listener = try await QUICTransport(tls: .insecure(identity: try Fixture.identity())).listen(on: .loopback(port: 0))
        let port = listener.port
        await listener.stop()
        try await Task.sleep(for: .milliseconds(100))

        var options = QUICOptions()
        options.connectTimeout = .seconds(2)
        let clock = ContinuousClock()
        let start = clock.now
        await #expect(throws: TransportError.self) {
            _ = try await QUICTransport(tls: .insecure(), options: options).connect(to: Endpoint(host: "127.0.0.1", port: port))
        }
        #expect(clock.now - start < .seconds(5) * ciSlack)
    }
}
