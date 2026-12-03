import Foundation
import RDSecurity
import Testing
@testable import RDTransport

enum Fixture {
    /// Fixture-only passphrase for the committed test identity. Never used outside tests.
    static let passphrase = "rdkit-test-fixture"

    static func identity() throws -> TLSIdentity {
        let url = try #require(Bundle.module.url(forResource: "test-identity", withExtension: "p12", subdirectory: "Fixtures"))
        return try TLSIdentity.importPKCS12(try Data(contentsOf: url), passphrase: passphrase)
    }
}

/// Every await on the network or on another task goes through this, so a broken test fails
/// with `timedOut` instead of hanging the run.
func within<T: Sendable>(
    _ duration: Duration = .seconds(10) * ciSlack, _ operation: @escaping @Sendable () async throws -> T
) async throws -> T {
    try await withTimeout(duration, operation)
}

/// The first element of a single-consumer stream.
func first<S: AsyncSequence & Sendable>(_ sequence: S) async throws -> S.Element where S.Element: Sendable {
    try await within {
        for try await element in sequence { return element }
        throw TransportError.connectionClosed
    }
}

/// Upper bounds on wall-clock time stretch on CI (`CI` is set by GitHub Actions): shared runners stall for seconds
/// at a time while the parallel tests run, which says nothing about the code under test.
let ciSlack = ProcessInfo.processInfo.environment["CI"] == nil ? 1 : 5
