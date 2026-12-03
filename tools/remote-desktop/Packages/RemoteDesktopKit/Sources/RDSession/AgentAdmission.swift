import Foundation
import RDSecurity
import RDTransport

/// What to do when Tailscale is asked who a peer is (docs/M3-DESIGN.md §5.3).
public enum WhoisMode: String, Sendable, Codable, CaseIterable {
    /// Never ask.
    case off
    /// Ask. A definite "another user" or "unknown peer" refuses; if the question cannot be
    /// asked, admit and warn. The default: the other layers still hold, and a Tailscale update
    /// that breaks the check must not lock the owner out of the Mac.
    case enforceWhenAvailable
    /// Ask, and refuse when the question cannot be asked.
    case required
}

public struct AdmissionPolicy: Sendable, Equatable {
    /// The peer's address must be a Tailscale address (100.64.0.0/10 or fd7a:115c:a1e0::/48).
    public var requireTailscaleSource: Bool
    /// Accept a peer whose address is one of this Mac's own. Off: a process on the Mac can reach
    /// the Mac's Tailscale address, and `whois` would call it "this Mac, your user".
    public var allowLocalPeers: Bool
    public var whois: WhoisMode
    /// How many unpaired connections may be pairing at once while a window is open.
    public var maxPairingConnections: Int

    public init(
        requireTailscaleSource: Bool = true, allowLocalPeers: Bool = false, whois: WhoisMode = .enforceWhenAvailable,
        maxPairingConnections: Int = 2
    ) {
        self.requireTailscaleSource = requireTailscaleSource
        self.allowLocalPeers = allowLocalPeers
        self.whois = whois
        self.maxPairingConnections = maxPairingConnections
    }

    /// For the in-process self-tests and the loopback viewer: peers on 127.0.0.1, no Tailscale
    /// involved. Certificates are still pinned both ways.
    public static let loopback = AdmissionPolicy(requireTailscaleSource: false, allowLocalPeers: true, whois: .off)
}

public enum RefusalReason: String, Sendable, Codable {
    case noCertificate, notPaired, notTailscale, localPeer
    case whoisPeerNotFound, whoisDifferentUser, whoisUnavailable, tooManyPairingConnections
}

/// What the agent does with an accepted connection. Exactly one of these, before anything else
/// touches the connection.
public enum Admission: Sendable, Equatable {
    /// A paired device: build an `AgentSession`. The peer is `nil` when whois was off or could not run.
    case session(PairedDevice, TailscalePeer?)
    /// Not paired, but a pairing window is open: run a `PairingResponder`, then call
    /// `AgentAdmission.pairingEnded()` (or use `AgentAdmission.pair`, which does both).
    case pairing(TailscalePeer?)
    /// Close the connection with `CloseCode.unauthorized`.
    case refused(RefusalReason)
}

/// The agent's gate (docs/M3-DESIGN.md §4.3). In order: a certificate was presented, the source
/// address is Tailscale, it is not this Mac, the certificate is paired (or a window is open), and
/// Tailscale says the peer belongs to the Mac's own user.
public actor AgentAdmission {
    public private(set) var policy: AdmissionPolicy
    /// True after an admission whose whois question could not be asked; false again after one
    /// that could. For the menu's "Identity check unavailable" line.
    public private(set) var identityCheckUnavailable = false
    /// Unpaired connections that are pairing right now.
    public private(set) var activePairingConnections = 0

    private let authority: PairingAuthority
    private let whois: (any TailscaleWhois)?
    private let localAddresses: @Sendable () -> [String]

    /// - Parameters:
    ///   - whois: Asks Tailscale; `TailscaleCLI()` on the Mac. `nil` counts as "cannot ask".
    ///   - localAddresses: This Mac's own addresses, asked on every admission.
    public init(
        authority: PairingAuthority, whois: (any TailscaleWhois)?, policy: AdmissionPolicy = .init(),
        localAddresses: @escaping @Sendable () -> [String] = { LocalInterfaces.allAddresses() }
    ) {
        self.authority = authority
        self.whois = whois
        self.policy = policy
        self.localAddresses = localAddresses
    }

    /// Changes the rules for connections admitted from now on (the "Require Tailscale identity
    /// check" switch, say).
    public func setPolicy(_ policy: AdmissionPolicy) {
        self.policy = policy
    }

    public func admit(_ connection: any TransportConnection) async -> Admission {
        let policy = policy
        guard let fingerprint = connection.peerFingerprint else { return .refused(.noCertificate) }

        let address = connection.remoteAddress
        if policy.requireTailscaleSource {
            guard let address, TailscaleAddress.isTailscale(address) else { return .refused(.notTailscale) }
        }
        if !policy.allowLocalPeers, let address, localAddresses().contains(address) {
            return .refused(.localPeer)
        }
        // Before asking Tailscale: nobody else gets a process started on their behalf.
        guard await authority.classify(fingerprint) != .unknown else { return .refused(.notPaired) }

        var node: TailscalePeer?
        if policy.whois != .off {
            switch await identify(address) {
            case .peer(let peer): node = peer
            case .refused(let reason): return .refused(reason)
            case .unavailable:
                guard policy.whois == .enforceWhenAvailable else { return .refused(.whoisUnavailable) }
            }
        }

        // Again, after the wait: a revoke or a closed window in the meantime wins.
        switch await authority.classify(fingerprint) {
        case .paired(let device):
            return .session(device, node)
        case .pairingCandidate:
            guard activePairingConnections < policy.maxPairingConnections else {
                return .refused(.tooManyPairingConnections)
            }
            activePairingConnections += 1
            return .pairing(node)
        case .unknown:
            return .refused(.notPaired)
        }
    }

    /// Frees the slot a `.pairing` admission took. Call once per `.pairing`, when its connection is done.
    public func pairingEnded() {
        activePairingConnections = max(activePairingConnections - 1, 0)
    }

    /// Runs a `PairingResponder` for a connection admitted as `.pairing` and frees its slot afterwards.
    public func pair(
        _ connection: any TransportConnection, agent: AgentInfo, node: TailscalePeer?, timeout: Duration = .seconds(5)
    ) async -> Result<PairedDevice, PairingFailure> {
        let responder = PairingResponder(
            connection: connection, authority: authority, agent: agent, node: node, timeout: timeout)
        let result = await responder.run()
        pairingEnded()
        return result
    }

    // MARK: Whois

    private enum Identity {
        case peer(TailscalePeer)
        case refused(RefusalReason)
        case unavailable
    }

    /// The peer must be a node of the Mac's own Tailscale user, and not a tagged node.
    private func identify(_ address: String?) async -> Identity {
        guard let whois, let address, let own = await whois.status() else {
            identityCheckUnavailable = true
            return .unavailable
        }
        switch await whois.whois(address: address) {
        case .unavailable:
            identityCheckUnavailable = true
            return .unavailable
        case .notFound:
            identityCheckUnavailable = false
            return .refused(.whoisPeerNotFound)
        case .peer(let peer):
            identityCheckUnavailable = false
            guard peer.userID == own.userID, peer.tags.isEmpty else { return .refused(.whoisDifferentUser) }
            return .peer(peer)
        }
    }
}
