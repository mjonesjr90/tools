import Testing
@testable import RDTransport

@Test func endpointDefaultsToAgentPort() {
    #expect(Endpoint(host: "macbook-pro.example.ts.net").port == 7300)
}
