import Foundation
import RDProtocol
import RDSecurity
import RDTransport
import Synchronization
import Testing
@testable import RDSession

/// Answers as told, counts the questions, and can run a hook in the middle of one.
final class FakeWhois: TailscaleWhois {
    struct Script: Sendable {
        var own: TailscaleSelf? = TailscaleSelf(userID: 42, addresses: ["100.64.0.1"], dnsName: "test-mac.example.ts.net")
        var answer: WhoisResult = .peer(TailscalePeer(nodeID: "nTESTNODE", nodeName: "test-phone", userID: 42))
        var duringWhois: (@Sendable () async -> Void)?
    }
    let script: Mutex<Script>
    let asked = Mutex<[String]>([])

    init(_ script: Script = Script()) { self.script = Mutex(script) }

    func whois(address: String) async -> WhoisResult {
        asked.withLock { $0.append(address) }
        let current = script.withLock { $0 }
        await current.duringWhois?()
        return current.answer
    }

    func status() async -> TailscaleSelf? { script.withLock { $0.own } }
}

@Suite struct AgentAdmissionTests {
    static let phone = CertificateFingerprint(sha256OfDER: Data("phone".utf8))
    static let stranger = CertificateFingerprint(sha256OfDER: Data("stranger".utf8))
    static let phoneAddress = "100.64.0.2"
    static let sameUser = TailscalePeer(nodeID: "nTESTNODE", nodeName: "test-phone", userID: 42)
    static let device = PairedDevice(
        fingerprint: phone, name: "Test iPhone", model: "iPhone18,1", pairedAt: Date(timeIntervalSinceReferenceDate: 100))

    struct Rig {
        let authority: PairingAuthority
        let whois: FakeWhois
        let admission: AgentAdmission

        init(paired: Bool = true, whois script: FakeWhois.Script = .init(), policy: AdmissionPolicy = .init()) throws {
            authority = try PairingAuthority(store: InMemoryPairedDeviceStore(paired ? [AgentAdmissionTests.device] : []))
            whois = FakeWhois(script)
            admission = AgentAdmission(
                authority: authority, whois: whois, policy: policy, localAddresses: { ["127.0.0.1", "192.168.1.20", "100.64.0.1"] })
        }

        func admit(_ fingerprint: CertificateFingerprint? = AgentAdmissionTests.phone, from address: String? = AgentAdmissionTests.phoneAddress) async -> Admission {
            await admission.admit(connection(fingerprint, from: address))
        }
    }

    static func connection(_ fingerprint: CertificateFingerprint?, from address: String?) -> any TransportConnection {
        InMemoryTransport.makePair(options: .init(clientFingerprint: fingerprint, clientAddress: address)).server
    }

    @Test func aPairedDeviceOfTheSameUserGetsASession() async throws {
        let rig = try Rig()
        #expect(await rig.admit() == .session(Self.device, Self.sameUser))
        #expect(rig.whois.asked.withLock { $0 } == [Self.phoneAddress])
        #expect(await rig.admission.identityCheckUnavailable == false)
        // Over Tailscale's IPv6 range too.
        #expect(await rig.admit(from: "fd7a:115c:a1e0::2") == .session(Self.device, Self.sameUser))
    }

    @Test func theOrderOfTheChecks() async throws {
        let rig = try Rig()
        // No certificate beats everything else.
        #expect(await rig.admit(nil, from: "192.168.1.50") == .refused(.noCertificate))
        // Then the source address, even for a paired certificate.
        #expect(await rig.admit(from: "192.168.1.50") == .refused(.notTailscale))
        #expect(await rig.admit(from: "100.128.0.1") == .refused(.notTailscale))
        #expect(await rig.admit(from: nil) == .refused(.notTailscale))
        #expect(await rig.admit(from: "garbage") == .refused(.notTailscale))
        // Then "is it this Mac".
        #expect(await rig.admit(from: "100.64.0.1") == .refused(.localPeer))
        // Then the paired list.
        #expect(await rig.admit(Self.stranger) == .refused(.notPaired))
        // None of those asked Tailscale anything.
        #expect(rig.whois.asked.withLock { $0 }.isEmpty)
    }

    @Test func localPeersWhenAllowed() async throws {
        let rig = try Rig(policy: AdmissionPolicy(allowLocalPeers: true))
        #expect(await rig.admit(from: "100.64.0.1") == .session(Self.device, Self.sameUser))
    }

    @Test func theLoopbackPolicyAdmitsAPairedPeerOn127() async throws {
        let rig = try Rig(policy: .loopback)
        #expect(await rig.admit(from: "127.0.0.1") == .session(Self.device, nil))
        #expect(await rig.admit(Self.stranger, from: "127.0.0.1") == .refused(.notPaired))
        #expect(await rig.admit(nil, from: "127.0.0.1") == .refused(.noCertificate))
        #expect(rig.whois.asked.withLock { $0 }.isEmpty)
    }

    static let differentUser = WhoisResult.peer(TailscalePeer(nodeID: "nOTHER", nodeName: "someone-else", userID: 77))
    static let tagged = WhoisResult.peer(TailscalePeer(nodeID: "nTAG", nodeName: "server", userID: 42, tags: ["tag:server"]))

    /// §5.3's table: what whois says × the mode.
    @Test(arguments: [
        (WhoisResult.peer(sameUser), WhoisMode.enforceWhenAvailable, Admission.session(device, sameUser)),
        (.peer(sameUser), .required, .session(device, sameUser)),
        (.peer(sameUser), .off, .session(device, nil)),
        (differentUser, .enforceWhenAvailable, .refused(.whoisDifferentUser)),
        (differentUser, .required, .refused(.whoisDifferentUser)),
        (differentUser, .off, .session(device, nil)),
        (tagged, .enforceWhenAvailable, .refused(.whoisDifferentUser)),
        (tagged, .required, .refused(.whoisDifferentUser)),
        (.notFound, .enforceWhenAvailable, .refused(.whoisPeerNotFound)),
        (.notFound, .required, .refused(.whoisPeerNotFound)),
        (.notFound, .off, .session(device, nil)),
        (.unavailable("timed out"), .enforceWhenAvailable, .session(device, nil)),
        (.unavailable("timed out"), .required, .refused(.whoisUnavailable)),
        (.unavailable("timed out"), .off, .session(device, nil)),
    ])
    func whoisOutcomes(answer: WhoisResult, mode: WhoisMode, expected: Admission) async throws {
        let rig = try Rig(whois: .init(answer: answer), policy: AdmissionPolicy(whois: mode))
        #expect(await rig.admit() == expected)
        if mode == .off { #expect(rig.whois.asked.withLock { $0 }.isEmpty) }
    }

    @Test func whenTailscaleCannotBeAskedAtAll() async throws {
        // No status (so no "own user" to compare with).
        let noStatus = try Rig(whois: .init(own: nil))
        #expect(await noStatus.admit() == .session(Self.device, nil))
        #expect(await noStatus.admission.identityCheckUnavailable)
        await noStatus.admission.setPolicy(AdmissionPolicy(whois: .required))
        #expect(await noStatus.admit() == .refused(.whoisUnavailable))

        // No whois provider.
        let authority = try PairingAuthority(store: InMemoryPairedDeviceStore([Self.device]))
        let none = AgentAdmission(authority: authority, whois: nil, localAddresses: { [] })
        #expect(await none.admit(Self.connection(Self.phone, from: Self.phoneAddress)) == .session(Self.device, nil))
        #expect(await none.identityCheckUnavailable)
    }

    @Test func theWarningClearsWhenTheCheckWorksAgain() async throws {
        let rig = try Rig(whois: .init(answer: .unavailable("timed out")))
        _ = await rig.admit()
        #expect(await rig.admission.identityCheckUnavailable)
        rig.whois.script.withLock { $0.answer = .peer(Self.sameUser) }
        _ = await rig.admit()
        #expect(await rig.admission.identityCheckUnavailable == false)
    }

    @Test func aRevokeDuringTheCheckWins() async throws {
        let rig = try Rig()
        let authority = rig.authority
        rig.whois.script.withLock { $0.duringWhois = { try? await authority.revoke(Self.phone) } }
        #expect(await rig.admit() == .refused(.notPaired))
    }

    @Test func anUnpairedDeviceMayOnlyPairAndOnlyWhileAWindowIsOpen() async throws {
        let rig = try Rig(paired: false)
        #expect(await rig.admit() == .refused(.notPaired))
        await rig.authority.beginPairing()
        #expect(await rig.admit() == .pairing(Self.sameUser))
        #expect(await rig.admit(Self.stranger, from: "100.64.0.3") == .pairing(Self.sameUser))
        // Two at a time.
        #expect(await rig.admit(Self.stranger, from: "100.64.0.4") == .refused(.tooManyPairingConnections))
        #expect(await rig.admission.activePairingConnections == 2)
        await rig.admission.pairingEnded()
        #expect(await rig.admit(Self.stranger, from: "100.64.0.4") == .pairing(Self.sameUser))
        await rig.authority.cancelPairing()
        #expect(await rig.admit() == .refused(.notPaired))
    }

    @Test func anotherUsersDeviceCannotEvenPair() async throws {
        let rig = try Rig(paired: false, whois: .init(answer: Self.differentUser))
        await rig.authority.beginPairing()
        #expect(await rig.admit() == .refused(.whoisDifferentUser))
        #expect(await rig.admission.activePairingConnections == 0)
    }

    @Test func pairRunsTheResponderAndFreesTheSlot() async throws {
        let rig = try Rig(paired: false)
        let offer = await rig.authority.beginPairing()
        let (client, server) = InMemoryTransport.makePair(
            options: .init(clientFingerprint: Self.phone, clientAddress: Self.phoneAddress))
        guard case .pairing(let node) = await rig.admission.admit(server) else {
            Issue.record("expected pairing")
            return
        }
        #expect(await rig.admission.activePairingConnections == 1)
        let admission = rig.admission
        let serving = Task { await admission.pair(server, agent: PairingFixtures.agentInfo, node: node) }

        let stream = try await client.openStream(.pairing, direction: .bidirectional)
        let request = PairRequest(token: offer.token.base64URL, deviceName: "Test iPhone", deviceModel: "m", appVersion: "1")
        try await stream.send(Data(try PairingCodec.encode(.pairRequest(request)).encoded()), endOfStream: true)
        let device = try (try await within { await serving.value }).get()
        #expect(device.fingerprint == Self.phone)
        #expect(device.tailscaleNodeName == "test-phone")
        #expect(await rig.admission.activePairingConnections == 0)
        // And now it is a paired device.
        #expect(await rig.admit() == .session(device, Self.sameUser))
    }
}
