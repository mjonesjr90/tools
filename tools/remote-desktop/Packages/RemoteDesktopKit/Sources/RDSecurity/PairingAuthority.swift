import Foundation

/// An open pairing window: the token in the QR code and when it stops working.
public struct PairingOffer: Sendable, Equatable {
    public var token: PairingToken
    public var expires: Date

    public init(token: PairingToken, expires: Date) {
        self.token = token
        self.expires = expires
    }
}

/// What the agent makes of the certificate a peer presented.
public enum PeerClass: Sendable, Equatable {
    case paired(PairedDevice)
    /// Not paired, but a pairing window is open: it may try to pair, and nothing else.
    case pairingCandidate
    case unknown
}

public enum PairingFailure: String, Error, Sendable, Equatable, Codable {
    case badToken
    /// The window's time ran out between the TLS handshake and the request.
    case expired
    /// Too many wrong tokens; the window is now closed.
    case tooManyAttempts
    /// No pairing window is open.
    case notPairing
    /// The list of paired devices is full.
    case full
    /// The token was right but the device could not be saved.
    case storeFailed
    /// `PairingResponder` only: the connection never produced a usable request (nothing in
    /// time, a malformed or oversized message, or the device hung up).
    case noRequest
}

/// The one source of truth for "who may connect" on the agent (docs/M3-DESIGN.md §3.3).
///
/// Pure logic: the clock and the token source are injected, the list lives in a
/// `PairedDeviceStore`. The token is held in memory only and is never logged.
public actor PairingAuthority {
    /// A window closes after this many wrong tokens.
    public static let maxAttempts = 5
    public static let maxDevices = 16

    /// The paired devices after every change (pair, revoke, rename, a device connecting),
    /// starting with the current list. **Single consumer.**
    public nonisolated let changes: AsyncStream<[PairedDevice]>
    /// The pairing window whenever it opens or closes (`nil` = closed), starting with the current
    /// one. A window that merely runs out of time is reported when something next asks.
    /// **Single consumer.**
    public nonisolated let offers: AsyncStream<PairingOffer?>

    /// Oldest pairing first.
    public private(set) var devices: [PairedDevice]

    private let store: any PairedDeviceStore
    private let now: @Sendable () -> Date
    private let makeToken: @Sendable () -> PairingToken
    private let changeContinuation: AsyncStream<[PairedDevice]>.Continuation
    private let offerContinuation: AsyncStream<PairingOffer?>.Continuation
    private var offer: PairingOffer?
    private var wrongAttempts = 0

    /// - Throws: Whatever the store throws when the list cannot be loaded.
    public init(
        store: any PairedDeviceStore, now: @escaping @Sendable () -> Date = { Date() },
        makeToken: @escaping @Sendable () -> PairingToken = { PairingToken.random() }
    ) throws {
        self.store = store
        self.now = now
        self.makeToken = makeToken
        devices = try store.load().sorted { $0.pairedAt < $1.pairedAt }
        (changes, changeContinuation) = AsyncStream.makeStream(bufferingPolicy: .bufferingNewest(8))
        (offers, offerContinuation) = AsyncStream.makeStream(bufferingPolicy: .bufferingNewest(8))
        changeContinuation.yield(devices)
        offerContinuation.yield(nil)
    }

    deinit {
        changeContinuation.finish()
        offerContinuation.finish()
    }

    // MARK: Pairing window

    /// The open window, or `nil`. A window whose time has run out is closed here.
    public var pairingOffer: PairingOffer? {
        expireIfNeeded()
        return offer
    }

    /// Opens a pairing window with a fresh token, replacing any open one (whose token stops working).
    @discardableResult
    public func beginPairing(lifetime: Duration = .seconds(120)) -> PairingOffer {
        let seconds = Double(lifetime.components.seconds) + Double(lifetime.components.attoseconds) / 1e18
        let new = PairingOffer(token: makeToken(), expires: now().addingTimeInterval(seconds))
        offer = new
        wrongAttempts = 0
        offerContinuation.yield(new)
        return new
    }

    /// Closes the window. Devices that are already paired are not affected.
    public func cancelPairing() {
        closeWindow()
    }

    private func closeWindow() {
        guard offer != nil else { return }
        offer = nil
        wrongAttempts = 0
        offerContinuation.yield(nil)
    }

    private func expireIfNeeded() {
        if let offer, now() >= offer.expires { closeWindow() }
    }

    // MARK: Who is this

    /// Classifies the certificate a peer presented in TLS. `nil` (no certificate) is always unknown.
    public func classify(_ fingerprint: CertificateFingerprint?) -> PeerClass {
        guard let fingerprint else { return .unknown }
        if let device = devices.first(where: { $0.fingerprint == fingerprint }) { return .paired(device) }
        return pairingOffer == nil ? .unknown : .pairingCandidate
    }

    /// For `TLSConfiguration.agent`: accepts a paired certificate, or any certificate while a
    /// pairing window is open (such a peer then reaches only the pairing stream).
    public nonisolated var verifier: any PeerVerifier { AuthorityVerifier(authority: self) }

    // MARK: Changing the list

    /// Trades the token for a place on the list.
    ///
    /// - Parameters:
    ///   - fingerprint: The certificate the device presented **in TLS**, never a value it sent.
    ///   - node: The Tailscale node it came from, if known. Stored for display.
    /// - Returns: The new record. A wrong token counts against the window: the fifth closes it.
    ///   A right token closes it too (single use). Pairing a fingerprint that is already paired
    ///   replaces its record.
    public func redeem(
        _ token: PairingToken, fingerprint: CertificateFingerprint, name: String, model: String, node: TailscalePeer?
    ) -> Result<PairedDevice, PairingFailure> {
        guard let offer else { return .failure(.notPairing) }
        guard now() < offer.expires else {
            closeWindow()
            return .failure(.expired)
        }
        guard token == offer.token else {
            wrongAttempts += 1
            if wrongAttempts >= Self.maxAttempts {
                closeWindow()
                return .failure(.tooManyAttempts)
            }
            return .failure(.badToken)
        }
        let existing = devices.firstIndex { $0.fingerprint == fingerprint }
        guard existing != nil || devices.count < Self.maxDevices else { return .failure(.full) }

        let device = PairedDevice(
            fingerprint: fingerprint, name: Self.clean(name, fallback: "Unnamed device"),
            model: Self.clean(model, fallback: "Unknown"), pairedAt: now(), tailscaleNodeID: node?.nodeID,
            tailscaleNodeName: node?.nodeName)
        do {
            try store.save(device)
        } catch {
            // The window stays open: the same code can be tried again once the store works.
            return .failure(.storeFailed)
        }
        if let existing {
            devices.remove(at: existing)
        }
        devices.append(device)
        closeWindow()
        changeContinuation.yield(devices)
        return .success(device)
    }

    /// Removes a device from the list. Its certificate fails TLS from now on; a session it has
    /// open is the caller's to close (watch `changes`). Revoking an unknown fingerprint does nothing.
    public func revoke(_ fingerprint: CertificateFingerprint) throws {
        guard let index = devices.firstIndex(where: { $0.fingerprint == fingerprint }) else { return }
        try store.remove(fingerprint)
        devices.remove(at: index)
        changeContinuation.yield(devices)
    }

    /// Changes the name shown for a device.
    public func rename(_ fingerprint: CertificateFingerprint, to name: String) throws {
        guard let index = devices.firstIndex(where: { $0.fingerprint == fingerprint }) else { return }
        var device = devices[index]
        device.name = Self.clean(name, fallback: device.name)
        guard device != devices[index] else { return }
        try store.save(device)
        devices[index] = device
        changeContinuation.yield(devices)
    }

    /// Records that a paired device started a session now. A failure to save is ignored: the
    /// date is informational.
    public func noteConnected(_ fingerprint: CertificateFingerprint) {
        guard let index = devices.firstIndex(where: { $0.fingerprint == fingerprint }) else { return }
        devices[index].lastConnectedAt = now()
        try? store.save(devices[index])
        changeContinuation.yield(devices)
    }

    /// Trims, drops control characters and cuts to `PairedDevice.maxNameLength`.
    private static func clean(_ text: String, fallback: String) -> String {
        let scalars = text.unicodeScalars.filter { !CharacterSet.controlCharacters.contains($0) }
        let cleaned = String(String.UnicodeScalarView(scalars)).trimmingCharacters(in: .whitespacesAndNewlines)
        return cleaned.isEmpty ? fallback : String(cleaned.prefix(PairedDevice.maxNameLength))
    }
}

private struct AuthorityVerifier: PeerVerifier {
    let authority: PairingAuthority

    func verify(certificateChain: [Data]) async -> Bool {
        guard let leaf = certificateChain.first else { return false }
        return await authority.classify(CertificateFingerprint(sha256OfDER: leaf)) != .unknown
    }
}

extension TLSConfiguration {
    /// Agent: present `identity`, demand a client certificate, trust what `authority` trusts.
    public static func agent(identity: TLSIdentity, authority: PairingAuthority) -> TLSConfiguration {
        TLSConfiguration(identity: identity, verifier: authority.verifier, requireClientCertificate: true)
    }
}
