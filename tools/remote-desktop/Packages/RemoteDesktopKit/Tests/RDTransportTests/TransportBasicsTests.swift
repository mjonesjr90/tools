import Foundation
import RDSecurity
import Testing
@testable import RDTransport

@Suite struct TransportBasicsTests {
    @Test func endpointDefaultsToAgentPort() {
        #expect(Endpoint(host: "macbook-pro.example.ts.net").port == 7300)
    }

    @Test func bindingPort() {
        #expect(ListenerBinding.any(port: 1).port == 1)
        #expect(ListenerBinding.loopback(port: 2).port == 2)
        #expect(ListenerBinding.address("100.64.0.1", port: 3).port == 3)
    }

    @Test func datagramLimitFitsTailscaleMTU() {
        // IPv6 (40) + UDP (8) + QUIC short header with a 20-byte connection ID and 4-byte packet
        // number (25) + AEAD tag (16) + DATAGRAM frame type and length (3).
        #expect(defaultMaxDatagramPayload + 40 + 8 + 25 + 16 + 3 <= 1280)
    }

    @Test func timeoutReturnsTheValue() async throws {
        #expect(try await withTimeout(.seconds(5)) { 42 } == 42)
    }

    @Test func timeoutFiresEvenIfTheOperationIgnoresCancellation() async {
        let clock = ContinuousClock()
        let start = clock.now
        await #expect(throws: TransportError.timedOut) {
            try await withTimeout(.milliseconds(50)) {
                // Deliberately not cancellable.
                await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                    DispatchQueue.global().asyncAfter(deadline: .now() + 10) { continuation.resume() }
                }
            }
        }
        // Far less than the 10 s the operation takes, with room for a slow CI runner.
        #expect(clock.now - start < .seconds(5) * ciSlack)
    }

    @Test func timeoutPropagatesErrorsAndCancellation() async {
        await #expect(throws: TransportError.streamClosed) {
            try await withTimeout(.seconds(5)) { throw TransportError.streamClosed }
        }
        let task = Task {
            try await withTimeout(.seconds(30)) { try await Task.sleep(for: .seconds(30)) }
        }
        task.cancel()
        await #expect(throws: CancellationError.self) { try await task.value }
    }
}

@Suite struct PairedHostEndpointTests {
    @Test func oneEndpointPerAddressInOrder() throws {
        let host = PairedHost(
            id: "agent-1", name: "Test Mac", addresses: ["100.101.102.103", "test-mac.example.ts.net"], port: 7400,
            fingerprint: CertificateFingerprint(sha256OfDER: Data("agent".utf8)), pairedAt: Date())
        #expect(
            host.endpoints == [
                Endpoint(host: "100.101.102.103", port: 7400), Endpoint(host: "test-mac.example.ts.net", port: 7400),
            ])
    }
}
