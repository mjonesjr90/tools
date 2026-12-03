import Foundation
import Synchronization
import Testing
@testable import RDSecurity

/// A clock the test moves by hand.
final class TestClock: Sendable {
    private let value = Mutex(Date(timeIntervalSinceReferenceDate: 800_000_000))
    var now: Date { value.withLock { $0 } }
    func advance(_ seconds: TimeInterval) { value.withLock { $0 += seconds } }
}

/// Hands out tokens 1, 2, 3, … so a test knows each window's token.
final class TokenSequence: Sendable {
    private let next = Mutex<UInt8>(0)
    func make() -> PairingToken {
        next.withLock { value in
            value += 1
            return PairingToken(bytes: Array(repeating: value, count: 16))!
        }
    }
    static func token(_ index: UInt8) -> PairingToken { PairingToken(bytes: Array(repeating: index, count: 16))! }
}

/// A store that can be made to fail.
final class FlakyStore: PairedDeviceStore {
    struct Failure: Error {}
    let inner = InMemoryPairedDeviceStore()
    let failing = Mutex(false)
    func load() throws -> [PairedDevice] { inner.load() }
    func save(_ device: PairedDevice) throws {
        if failing.withLock({ $0 }) { throw Failure() }
        inner.save(device)
    }
    func remove(_ fingerprint: CertificateFingerprint) throws {
        if failing.withLock({ $0 }) { throw Failure() }
        inner.remove(fingerprint)
    }
}

@Suite struct PairingAuthorityTests {
    struct Rig {
        let clock = TestClock()
        let tokens = TokenSequence()
        let store: InMemoryPairedDeviceStore
        let authority: PairingAuthority

        init(devices: [PairedDevice] = []) throws {
            store = InMemoryPairedDeviceStore(devices)
            let clock = clock
            let tokens = tokens
            authority = try PairingAuthority(store: store, now: { clock.now }, makeToken: { tokens.make() })
        }

        func redeem(
            _ token: PairingToken, _ seed: UInt8, name: String = "Test iPhone", node: TailscalePeer? = nil
        ) async -> Result<PairedDevice, PairingFailure> {
            await authority.redeem(
                token, fingerprint: PairedSamples.fingerprint(seed), name: name, model: "iPhone18,1", node: node)
        }
    }

    static let wrong = TokenSequence.token(200)

    @Test func aWindowLastsTwoMinutes() async throws {
        let rig = try Rig()
        #expect(await rig.authority.pairingOffer == nil)
        let offer = await rig.authority.beginPairing()
        #expect(offer.token == TokenSequence.token(1))
        #expect(offer.expires == rig.clock.now.addingTimeInterval(120))
        #expect(await rig.authority.pairingOffer == offer)

        rig.clock.advance(119.9)
        #expect(await rig.authority.pairingOffer == offer)
        #expect(await rig.authority.classify(PairedSamples.fingerprint(1)) == .pairingCandidate)
        rig.clock.advance(0.1)
        #expect(await rig.authority.pairingOffer == nil)
        #expect(await rig.authority.classify(PairedSamples.fingerprint(1)) == .unknown)
        // Too late, and the window is gone for good.
        #expect(await rig.redeem(offer.token, 1) == .failure(.notPairing))
    }

    @Test func aRequestThatArrivesJustAfterExpiryIsToldSo() async throws {
        let rig = try Rig()
        let offer = await rig.authority.beginPairing(lifetime: .seconds(30))
        rig.clock.advance(30)
        // Nothing has looked at the window since it ran out.
        #expect(await rig.redeem(offer.token, 1) == .failure(.expired))
        #expect(await rig.redeem(offer.token, 1) == .failure(.notPairing))
        #expect(await rig.authority.devices.isEmpty)
    }

    @Test func theRightTokenPairsOnce() async throws {
        let rig = try Rig()
        let offer = await rig.authority.beginPairing()
        rig.clock.advance(10)
        let node = TailscalePeer(nodeID: "nTESTNODE", nodeName: "test-phone", userID: 42)
        let result = await rig.redeem(offer.token, 1, name: "  My\u{0} iPhone\n", node: node)
        let device = try result.get()
        #expect(device.fingerprint == PairedSamples.fingerprint(1))
        #expect(device.name == "My iPhone")
        #expect(device.pairedAt == rig.clock.now)
        #expect(device.tailscaleNodeID == "nTESTNODE" && device.tailscaleNodeName == "test-phone")
        #expect(device.lastConnectedAt == nil)
        #expect(await rig.authority.devices == [device])
        #expect(rig.store.load() == [device])

        // Single use: the window closed.
        #expect(await rig.authority.pairingOffer == nil)
        #expect(await rig.redeem(offer.token, 2) == .failure(.notPairing))
        #expect(await rig.authority.classify(PairedSamples.fingerprint(1)) == .paired(device))
        #expect(await rig.authority.classify(PairedSamples.fingerprint(2)) == .unknown)
        #expect(await rig.authority.classify(nil) == .unknown)
    }

    @Test func fiveWrongTokensCloseTheWindow() async throws {
        let rig = try Rig()
        let offer = await rig.authority.beginPairing()
        for _ in 0..<4 {
            #expect(await rig.redeem(Self.wrong, 1) == .failure(.badToken))
        }
        #expect(await rig.authority.pairingOffer != nil)
        #expect(await rig.redeem(Self.wrong, 1) == .failure(.tooManyAttempts))
        #expect(await rig.authority.pairingOffer == nil)
        // Even the right token is too late now.
        #expect(await rig.redeem(offer.token, 1) == .failure(.notPairing))
        #expect(await rig.authority.devices.isEmpty)
    }

    @Test func wrongTriesBeforeTheRightOneStillPair() async throws {
        let rig = try Rig()
        let offer = await rig.authority.beginPairing()
        for _ in 0..<4 { _ = await rig.redeem(Self.wrong, 1) }
        #expect(try (await rig.redeem(offer.token, 1)).get().fingerprint == PairedSamples.fingerprint(1))
    }

    @Test func aNewWindowReplacesTheOldToken() async throws {
        let rig = try Rig()
        let first = await rig.authority.beginPairing()
        for _ in 0..<3 { _ = await rig.redeem(Self.wrong, 1) }
        let second = await rig.authority.beginPairing()
        #expect(second.token == TokenSequence.token(2))
        #expect(await rig.redeem(first.token, 1) == .failure(.badToken))
        // The count started again with the new window: this is try 2 of 5, not 5 of 5.
        for _ in 0..<3 { #expect(await rig.redeem(Self.wrong, 1) == .failure(.badToken)) }
        #expect(try (await rig.redeem(second.token, 1)).get().name == "Test iPhone")
    }

    @Test func cancelClosesTheWindow() async throws {
        let rig = try Rig()
        let offer = await rig.authority.beginPairing()
        await rig.authority.cancelPairing()
        #expect(await rig.authority.pairingOffer == nil)
        #expect(await rig.redeem(offer.token, 1) == .failure(.notPairing))
        #expect(await rig.authority.classify(PairedSamples.fingerprint(1)) == .unknown)
    }

    @Test func pairingAgainReplacesTheRecord() async throws {
        let rig = try Rig()
        _ = await rig.redeem(await rig.authority.beginPairing().token, 1, name: "Old name")
        _ = await rig.redeem(await rig.authority.beginPairing().token, 2)
        rig.clock.advance(60)
        let again = try (await rig.redeem(await rig.authority.beginPairing().token, 1, name: "New name")).get()
        #expect(await rig.authority.devices.map(\.name) == ["Test iPhone", "New name"])
        #expect(again.pairedAt == rig.clock.now)
        #expect(rig.store.load().count == 2)
    }

    @Test func atMostSixteenDevices() async throws {
        let rig = try Rig(devices: (1...16).map { PairedSamples.device($0, pairedAt: TimeInterval($0)) })
        let offer = await rig.authority.beginPairing()
        #expect(await rig.redeem(offer.token, 17) == .failure(.full))
        // A full list does not use up the code, and one that is already on the list may pair again.
        #expect(await rig.authority.pairingOffer == offer)
        #expect(try (await rig.redeem(offer.token, 3, name: "Again")).get().name == "Again")
        #expect(await rig.authority.devices.count == 16)
    }

    @Test func revokeRemovesTheDevice() async throws {
        let rig = try Rig(devices: [PairedSamples.device(1), PairedSamples.device(2)])
        try await rig.authority.revoke(PairedSamples.fingerprint(1))
        try await rig.authority.revoke(PairedSamples.fingerprint(9))     // not on the list: nothing happens
        #expect(await rig.authority.devices == [PairedSamples.device(2)])
        #expect(rig.store.load() == [PairedSamples.device(2)])
        #expect(await rig.authority.classify(PairedSamples.fingerprint(1)) == .unknown)
    }

    @Test func renameAndNoteConnected() async throws {
        let rig = try Rig(devices: [PairedSamples.device(1)])
        try await rig.authority.rename(PairedSamples.fingerprint(1), to: String(repeating: "x", count: 100))
        #expect(await rig.authority.devices[0].name == String(repeating: "x", count: 64))
        try await rig.authority.rename(PairedSamples.fingerprint(1), to: "   ")
        #expect(await rig.authority.devices[0].name == String(repeating: "x", count: 64))
        rig.clock.advance(5)
        await rig.authority.noteConnected(PairedSamples.fingerprint(1))
        await rig.authority.noteConnected(PairedSamples.fingerprint(9))
        #expect(await rig.authority.devices[0].lastConnectedAt == rig.clock.now)
        #expect(rig.store.load() == (await rig.authority.devices))
    }

    @Test func loadsWhatTheStoreHoldsOldestFirst() async throws {
        let rig = try Rig(devices: [PairedSamples.device(2, pairedAt: 500), PairedSamples.device(1, pairedAt: 100)])
        #expect(await rig.authority.devices.map(\.fingerprint) == [PairedSamples.fingerprint(1), PairedSamples.fingerprint(2)])
    }

    @Test func aStoreFailureDoesNotPairAndDoesNotRevoke() async throws {
        let store = FlakyStore()
        let authority = try PairingAuthority(store: store)
        let offer = await authority.beginPairing()
        store.failing.withLock { $0 = true }
        let failed = await authority.redeem(
            offer.token, fingerprint: PairedSamples.fingerprint(1), name: "n", model: "m", node: nil)
        #expect(failed == .failure(.storeFailed))
        #expect(await authority.devices.isEmpty)
        #expect(await authority.classify(PairedSamples.fingerprint(1)) == .pairingCandidate)

        store.failing.withLock { $0 = false }
        let paired = await authority.redeem(
            offer.token, fingerprint: PairedSamples.fingerprint(1), name: "n", model: "m", node: nil)
        #expect((try? paired.get()) != nil)
        store.failing.withLock { $0 = true }
        await #expect(throws: FlakyStore.Failure.self) { try await authority.revoke(PairedSamples.fingerprint(1)) }
        // Still paired: a revoke that could not be saved must not look done.
        #expect(await authority.devices.count == 1)
    }

    @Test func changesAndOffersArePublished() async throws {
        let rig = try Rig()
        let changes = rig.authority.changes
        let offers = rig.authority.offers
        let offer = await rig.authority.beginPairing()
        let device = try (await rig.redeem(offer.token, 1)).get()
        try await rig.authority.revoke(device.fingerprint)

        var lists: [[PairedDevice]] = []
        for await list in changes {
            lists.append(list)
            if lists.count == 3 { break }
        }
        #expect(lists == [[], [device], []])
        var windows: [PairingOffer?] = []
        for await window in offers {
            windows.append(window)
            if windows.count == 3 { break }
        }
        #expect(windows == [nil, offer, nil])
    }

    @Test func theVerifierFollowsTheList() async throws {
        let rig = try Rig(devices: [PairedSamples.device(1)])
        let verifier = rig.authority.verifier
        // The verifier sees certificates, not fingerprints: make real ones.
        let paired = Data("paired device certificate".utf8)
        let stranger = Data("stranger certificate".utf8)
        _ = await rig.authority.redeem(
            await rig.authority.beginPairing().token, fingerprint: CertificateFingerprint(sha256OfDER: paired),
            name: "n", model: "m", node: nil)

        #expect(await verifier.verify(certificateChain: [paired]))
        #expect(!(await verifier.verify(certificateChain: [stranger])))
        #expect(!(await verifier.verify(certificateChain: [])))

        // While a window is open any certificate gets through TLS (and then only as far as pairing).
        await rig.authority.beginPairing()
        #expect(await verifier.verify(certificateChain: [stranger]))
        rig.clock.advance(121)
        #expect(!(await verifier.verify(certificateChain: [stranger])))

        try await rig.authority.revoke(CertificateFingerprint(sha256OfDER: paired))
        #expect(!(await verifier.verify(certificateChain: [paired])))
    }

    @Test func agentConfigurationDemandsAClientCertificate() async throws {
        let rig = try Rig()
        let identity = try EphemeralIdentityStore().loadOrCreate(commonName: "rd-agent").tls
        let configuration = TLSConfiguration.agent(identity: identity, authority: rig.authority)
        #expect(configuration.requireClientCertificate)
        #expect(configuration.identity?.certificateFingerprint == identity.certificateFingerprint)
        #expect(!(await configuration.verifier.verify(certificateChain: [Data("anyone".utf8)])))
    }
}
