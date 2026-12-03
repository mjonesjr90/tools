import Foundation
import RDSecurity
import Testing
@testable import RDSession

@Suite struct IdentitySelfTestTests {
    @Test func aSoftwareIdentityPassesOnLoopback() async throws {
        let identity = try EphemeralIdentityStore().loadOrCreate(commonName: "rd-agent")
        let report = await IdentitySelfTest.run(identity)
        #expect(report.passed, "\(report.summary)")
        #expect(report.protection == .software)
        #expect(report.failure == nil)
        #expect(report.fingerprint == identity.fingerprint.shortDescription)
        #expect(try #require(report.handshakeMilliseconds) < 5000)
        #expect(report.summary.hasPrefix("PASS (key: software"))
    }

    @Test func aFailureIsReportedNotThrown() {
        let report = IdentitySelfTest.Report(
            protection: .secureEnclave, fingerprint: "A1B2 C3D4 E5F6 0718", passed: false, failure: "timedOut")
        #expect(report.summary == "FAIL (key: secureEnclave, certificate A1B2 C3D4 E5F6 0718): timedOut")
    }
}
