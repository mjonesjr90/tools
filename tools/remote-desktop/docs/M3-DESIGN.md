# M3 design: Secure pairing

Status: proposed. Scope: milestone M3 of [PLAN.md](PLAN.md) (§3 Tailscale details, §4 Security). Builds on
[M1-DESIGN.md](M1-DESIGN.md) §3.4 (the TLS seams) and [M2-DESIGN.md](M2-DESIGN.md).

**Done when:** a phone is added by scanning the agent's QR code; both sides hold an in-process-generated
certificate and pin the other's; the agent listens only on its Tailscale address, checks the peer with Tailscale
`whois`, and refuses every device that is not paired; a device can be revoked and everyone disconnected from the
Mac's menu. *From here on it is safe to leave the agent running.*

**Not in M3, but given a slot here:** launch at login and keep-awake (M11), fast reconnect and session resumption
(M4), a share extension that would need a shared Keychain group (M11), embedded Tailscale (PLAN §3). §9 lists
what M3 deliberately leaves out of the threat model.

Markers: **[V]** = verified against the Xcode 27.2 SDKs (macOS 27.2, iOS 27.2) by header or swiftinterface, or by
running code on this Mac (§11 says which). **[A]** = assumed; the step that first uses it confirms it.

## 1. Decisions at a glance

| Topic | Decision |
|---|---|
| Identity | One self-signed **P-256** certificate per install, on both devices, made in-process with `swift-certificates`. The pin is the **SHA-256 of the certificate DER** (the existing `CertificateFingerprint`). |
| Key storage | Private key in the **Secure Enclave** where the platform lets us (a permanent Keychain key), else a software P-256 key in the Keychain. iOS: Secure Enclave, no signing change. Mac: Secure Enclave needs a Keychain entitlement (**owner decision, §10 Q1**); without it the Mac uses a software key in the login keychain. The package picks at run time and reports which it got. |
| Key → TLS | `SecIdentityCreate(nil, certificate, privateKey)` **[V]** → `sec_identity_create` → `QUIC.tls.localIdentity`. No PKCS#12, no certificate in the Keychain, no `kSecClassIdentity` query. Works with Secure Enclave keys for TLS 1.3 client and server auth over QUIC on macOS **[V, run]**; on iOS hardware **[A]** until go/no-go A (step 4). |
| Pinning | Mutual. Client: `PinnedPeerVerifier` with the one fingerprint from the QR code. Agent: `PairingAuthority.verifier`, backed by the paired-device list. `requireClientCertificate = true`. `InsecureAcceptAnyPeer` leaves the apps. |
| Pairing | QR code = address, port, **one-time 128-bit token**, agent fingerprint. The client connects with TLS pinned to that fingerprint, presents its own certificate, and sends the token on a new `pairing` stream. The agent records the fingerprint **it saw in TLS**. Token: 120 s, single use, 5 wrong tries closes the window. |
| Unpaired peers | Fail the **TLS handshake** unless a pairing window is open. While one is open they reach only the pairing stream; `AgentSession` is never built for them. |
| Bind | `ListenerBinding.address(<Tailscale IPv4>)`, never `.any`. A `ListenerSupervisor` waits for the address, rebinds when it changes, and stops when Tailscale goes away. Restricts as intended on this Mac **[V, run]**. |
| `whois` | Per connection, the agent asks the Tailscale **CLI** (`tailscale whois --json <ip>`, 20–30 ms **[V, run]**) and requires the same Tailscale user as the Mac. "Peer not found" or "different user" always refuses. If the check cannot run, the default is to allow and warn (**§10 Q2**). |
| Storage | Mac paired devices: Keychain. iOS paired hosts: a JSON file in Application Support (public data, sandboxed). iOS and Mac identity: Keychain. Default access groups only; nothing shared between apps. |
| iOS UI | The M1 host form becomes a paired-hosts list; **Add Mac** scans the QR code (VisionKit), with a paste fallback for the Simulator. |
| Mac UI | Pairing window with the QR code; paired-devices submenu with **Revoke**; **Disconnect All**; the indicator shows the *paired* name. |
| Logging | Connection events only, as typed values (`ConnectionEvent`), to `os.Logger` and a small rotating file. No content, no tokens. |
| Modules | No new package product. `RDSecurity` gains the `swift-certificates` dependency; pairing wire types go in `RDProtocol`; sessions in `RDSession`. **No `project.pbxproj` package edits.** |
| Protocol version | Stays `1`. Additive: one new stream kind, `pairing` (`0x06`). |

## 2. Identity and keys (`RDSecurity`)

### 2.1 Dependency

```swift
// Packages/RemoteDesktopKit/Package.swift
dependencies: [
    .package(url: "https://github.com/apple/swift-certificates.git", exact: "1.21.2"),
    .package(url: "https://github.com/apple/swift-asn1.git", exact: "1.7.6"),
],
.target(name: "RDSecurity", dependencies: [
    .product(name: "X509", package: "swift-certificates"),
    .product(name: "SwiftASN1", package: "swift-asn1"),     // DER.Serializer
]),
```

- 1.21.2 and 1.7.6 are the newest tags today; `swift-crypto` comes in transitively at 5.2.0 **[V: resolved]**.
  `X509` builds in Swift 6 mode for macOS 26 and for `arm64-apple-ios27.0` **[V: built]**. A clean debug build of
  the three packages took about 10 s here. A release spike binary was about 7.5 MB unstripped, most of it
  BoringSSL from `_CryptoExtras`; acceptable.
- `RDSecurity` keeps using the SDK's `CryptoKit` directly; it does not import `Crypto`.
- Only `RDSecurity` imports `X509`. The apps already link `RDSecurity`, and Xcode resolves a local package's
  remote dependencies by itself **[A]**, so neither `project.pbxproj` changes for this.
- `Package.resolved` is ignored by the root `.gitignore` today. With a network dependency it should be committed
  so CI and both machines build the same transitive versions (§10 Q6).

### 2.2 Certificate

`CertificateFactory.selfSigned(commonName:key:)` builds, with `X509.Certificate` **[V: this exact shape compiled
and ran]**:

| Field | Value |
|---|---|
| Version, serial | v3, `Certificate.SerialNumber()` (random) |
| Subject = issuer | `CN=rd-agent` or `CN=rd-client`. No device or user name in the certificate. |
| Validity | now − 1 day … now + 30 years. Nothing checks it: the pin is on the exact bytes. |
| Key, signature | P-256, `ecdsaWithSHA256`, signed through `Certificate.PrivateKey(secKey)` **[V: accepts a Secure Enclave `SecKey`]** |
| Extensions | critical `BasicConstraints.notCertificateAuthority`, critical `KeyUsage(digitalSignature: true)`, `ExtendedKeyUsage([.serverAuth, .clientAuth])` |

The certificate is made once and stored next to its key. Losing it means a new fingerprint and re-pairing
everything, so it has the same durability as the key (§2.4). There is no rotation in M3.

### 2.3 From key to `sec_identity_t`

```swift
extension TLSIdentity {
    /// Pairs a certificate with its private key. The key may live in the Secure Enclave.
    public static func make(certificateDER: Data, privateKey: SecKey) throws(TLSIdentityError) -> TLSIdentity
}
```

`SecCertificateCreateWithData` → `SecIdentityCreate(nil, cert, key)` → `sec_identity_create` → the existing
`quic.tls.localIdentity(_:)`. `SecIdentityCreate` is in the public `SecIdentity.h` of **both** SDKs
(`API_AVAILABLE(macos(10.12), ios(11.2))`) **[V]**; it returns `nil` if the key does not match the certificate.
This is what makes the design small: the M1 doc assumed the identity would have to come out of the Keychain as a
`kSecClassIdentity` item (certificate and key both stored, matched by public-key hash). That is not needed.

**Does a Secure Enclave key work for TLS 1.3 in Network.framework?** A spike built the package's own
`QUICTransport` with identities made this way and ran listener and client on loopback:

| Case | Result on this Mac (macOS 27.2.1, Apple silicon) |
|---|---|
| Software `SecKey` on both sides, mutual pin | Handshake and echo OK. Agent saw the client's fingerprint, client saw the agent's. **[V]** |
| Secure Enclave `SecKey` (`kSecAttrTokenIDSecureEnclave`, non-permanent) as **server and client** identity | Same, OK. **[V]** |
| Client certificate the agent does not pin | Agent's validator returns false; client's `connect` returns, then the connection closes. **[V]** |
| Client with **no** certificate, listener `peerAuthentication(.required)` | Refused the same way. No stream data reached the agent. **[V]** |

So Secure Enclave + TLS is workable on macOS. On iOS the same public API is in the SDK **[V]** but the handshake
with a real Secure Enclave has not been run **[A]**; go/no-go A (step 4) settles it before anything depends on
it. The fallback is already the second code path: a software key.

Two things the spike showed that the design must respect:

- **TLS 1.3 order.** The client reaches `.ready` *before* the agent has judged its certificate. A refused client
  sees a successful `connect` and then a close (8 ms later on loopback). The client must treat "closed before
  `helloAck`" as a possible refusal (§4.4), and must not show "Connected" on `.ready`.
- **The listener hands connections over early.** `QUICListener` yields a connection before its handshake has
  finished, so the accept loop saw the refused, certificate-less connection (it then ended with
  `connectionClosed`). From M3 the listener yields a connection only once it is `.ready` (step 2), and the agent
  still never trusts a connection whose `peerFingerprint` is `nil`.

### 2.4 Where the key lives

```swift
public enum KeyProtection: String, Sendable, Codable { case secureEnclave, software }

public struct DeviceIdentity: Sendable {
    public let tls: TLSIdentity
    public let protection: KeyProtection
}

public protocol IdentityStore: Sendable {
    /// Loads the identity, creating key and certificate on first use.
    func loadOrCreate(commonName: String) throws(IdentityStoreError) -> DeviceIdentity
    /// Deletes key and certificate. Every pairing made with them is dead afterwards.
    func delete() throws(IdentityStoreError)
}

public struct KeychainIdentityStore: IdentityStore {
    /// - Parameters:
    ///   - service: Names the items, e.g. "com.malcomjones.remotedesktop.identity".
    ///   - dataProtectionKeychain: iOS: always true. Mac: true only with the Keychain entitlement (§10 Q1).
    ///   - accessibility: `.whenUnlockedThisDeviceOnly` on iOS, `.afterFirstUnlockThisDeviceOnly` on the Mac.
    public init(service: String, dataProtectionKeychain: Bool, accessibility: KeyAccessibility,
                preferSecureEnclave: Bool = true)
}

/// A software key held in memory. For tests, the self-tests and the loopback viewer.
public struct EphemeralIdentityStore: IdentityStore { public init() }
```

`KeychainIdentityStore.loadOrCreate` tries these in order and remembers nothing but what is in the Keychain:

| # | Path | Platforms | How |
|---|---|---|---|
| 1 | **Secure Enclave, permanent key** | iOS devices; Mac with the entitlement | `SecKeyCreateRandomKey` with `kSecAttrTokenIDSecureEnclave`, `kSecAttrIsPermanent: true`, `kSecAttrApplicationTag`, `kSecAttrAccessControl` = `SecAccessControlCreateWithFlags(accessibility, .privateKeyUsage)`, and `kSecUseDataProtectionKeychain: true`. Found again with `SecItemCopyMatching(kSecClassKey, tag, kSecReturnRef)`. All constants **[V]**; behaviour with the entitlement **[A]**. |
| 2 | **Software, permanent key in the data-protection Keychain** | iOS Simulator; iOS devices if 1 fails; Mac with the entitlement but no Secure Enclave | The same call without the token ID. **[A]** |
| 3 | **Software key as a generic password in the login keychain** | Mac without the entitlement | `SecKeyCreateRandomKey` (non-permanent) → `SecKeyCopyExternalRepresentation` → `SecItemAdd(kSecClassGenericPassword)`; loaded with `SecKeyCreateWithData`. The item's access list is the agent's code signature, so another app reading it gets a system prompt. **[A]** |

The certificate DER is a generic-password item in the same keychain as the key, under the same service.

Why the Mac needs a decision: without an entitlement, a permanent Secure Enclave key fails with `-34018`
(`errSecMissingEntitlement`), with or without `kSecUseDataProtectionKeychain` **[V, run from an unsigned tool]**.
The data-protection Keychain on macOS wants `keychain-access-groups` (and so a provisioning profile). The agent
has no entitlements file today (`ENABLE_APP_SANDBOX = NO`, `ENABLE_HARDENED_RUNTIME = YES`, no
`CODE_SIGN_ENTITLEMENTS`) **[V]**.

Rejected: keeping a Secure Enclave key outside the Keychain. A CryptoKit `SecureEnclave.P256.Signing.PrivateKey`
needs no entitlement and its `dataRepresentation` can be stored anywhere, but TLS needs a `SecKey`, and the only
way from that blob to a `SecKey` is the undocumented `"toid"` attribute of `SecKeyCreateWithData`. It works
**[V, run]** and it is not in any public header **[V]**, so it is not used.

Accessibility: the Mac must answer while its screen is locked (M2 unlocks the Mac from the phone), hence
`AfterFirstUnlockThisDeviceOnly`. The phone only connects in the foreground, hence `WhenUnlockedThisDeviceOnly`.
Neither key syncs or restores to another device.

Deleting the iOS app leaves its Keychain items behind **[A]**. A reinstall therefore comes back with the same
identity and an empty hosts list; pairing again replaces the Mac's record for that fingerprint (§3.4).

## 3. Pairing

### 3.1 QR payload

One line of text, shown as a QR code (`CIFilter.qrCodeGenerator()` **[V]**, correction level M) and copyable:

```
rdpair:1?a=100.101.102.103&h=macbook-pro.example.ts.net&p=7300&t=<22 chars>&f=<43 chars>&n=MacBook%20Pro
```

| Key | Meaning | Rules |
|---|---|---|
| `rdpair:1` | Scheme and payload version | A decoder refuses any other version. |
| `a` | Tailscale IPv4 address the agent is listening on | Required. Must be in 100.64.0.0/10. |
| `h` | MagicDNS name (`Self.DNSName` from `tailscale status --json` **[V: key exists]**) | Optional. A fallback if the address changes. |
| `p` | Port | Optional, default 7300. |
| `t` | One-time token, 16 random bytes, base64url without padding | Required, exactly 16 bytes. |
| `f` | SHA-256 of the agent's certificate DER, base64url without padding | Required, exactly 32 bytes. |
| `n` | Agent display name, percent-encoded UTF-8 | Optional, at most 64 characters, for the UI only. |

Unknown keys are ignored; the whole string is at most 512 bytes. About 150 characters, so a version-8 QR code.
It is deliberately not a registered URL scheme: only the app's own scanner reads it (§9).

```swift
public struct PairingPayload: Sendable, Equatable {               // RDSecurity/PairingPayload.swift
    public var address: String
    public var hostName: String?
    public var port: UInt16
    public var token: PairingToken
    public var fingerprint: CertificateFingerprint
    public var agentName: String?
    public init(address: String, hostName: String? = nil, port: UInt16 = 7300, token: PairingToken,
                fingerprint: CertificateFingerprint, agentName: String? = nil)
    public init(parsing text: String) throws(PairingPayloadError)   // .notAPairingCode, .unsupportedVersion, .invalid(field)
    public var text: String
}
public struct PairingToken: Sendable, Equatable {                 // == is constant-time
    public static let byteCount = 16
    public init?(bytes: [UInt8])
    public init?(base64URL: String)
    public static func random() -> PairingToken                   // SystemRandomNumberGenerator
    public var base64URL: String
}
```

`CertificateFingerprint` gains `Codable` (as lowercase hex), `init?(base64URL:)`, `base64URL` and
`shortDescription` (the first 8 bytes as `A1B2 C3D4 E5F6 0718`, for people).

### 3.2 The exchange

```
Mac menu › Pair New Device…                           iPhone › Add Mac › scan
  authority.beginPairing() → token, 120 s
  QR(address, port, token, agent fingerprint)  ─────►  PairingPayload(parsing:)
                                                       QUIC connect to a:p
                                                         TLS: client pins f; presents its own certificate
  TLS: unknown certificate accepted *because a window is open*
  admission → .pairing                          ◄─────  opens stream [0x06]
                                                ◄─────  pairRequest { token, deviceName, deviceModel, appVersion }
  authority.redeem(token, fingerprint seen in TLS)
  store PairedDevice; close the window
  pairResult { ok, agentID, agentName,          ─────►  store PairedHost(fingerprint f, addresses a + h)
               addresses, hostName }                    close; connect again as a paired device
```

- **How the client proves it holds the token:** it sends it. That is enough here because the channel is already
  authenticated to the agent: the client pinned `f` from the same QR code, so nobody in the middle can read or
  replay the token, and the token never travels before that pin has passed. No PAKE or HMAC is needed.
- **How the client hands over its certificate:** in the TLS handshake. The agent records
  `connection.peerFingerprint`, never a value from the message, so possession of the private key is proven by
  TLS itself.
- **How the agent proves itself:** by owning the certificate with fingerprint `f`.
- After `pairResult` the pairing connection ends. The client then connects normally; from that moment the
  agent's verifier accepts it on the paired list, not on the window.

Wire (`RDProtocol`): `StreamKind.pairing = 0x06`, bidirectional, client-opened, JSON in `Frame(kind: .control)`
with the same envelope as control messages, `FrameDecoder(maxPayloadSize: 1024)`.

```swift
public enum PairingMessage: Sendable, Equatable {                  // RDProtocol/PairingMessage.swift
    case pairRequest(PairRequest)      // token (base64url), deviceName, deviceModel, appVersion
    case pairResult(PairResult)
    case unknown(type: String)
}
public struct PairResult: Sendable, Equatable, Codable {
    public var ok: Bool
    public var failure: Failure?        // string-backed: badToken, expired, tooManyAttempts, notPairing, full, denied
    public var agentID: String?         // a UUID the agent keeps; lets the client replace an old entry for the same Mac
    public var agentName: String?
    public var addresses: [String]?     // Tailscale addresses the agent listens on, IPv4 first
    public var hostName: String?
}
public enum PairingCodec { static func encode(_:) throws -> Frame; static func decode(_:) throws -> PairingMessage }
```

### 3.3 Agent side: `PairingAuthority` (`RDSecurity`)

The one source of truth for "who may connect". Pure logic with an injected clock and random source, so every rule
below is a unit test.

```swift
public struct PairedDevice: Sendable, Codable, Equatable, Identifiable {
    public var id: CertificateFingerprint { fingerprint }
    public var fingerprint: CertificateFingerprint
    public var name: String                  // from pairRequest, cut to 64 characters
    public var model: String
    public var pairedAt: Date
    public var lastConnectedAt: Date?
    public var tailscaleNodeID: String?      // Node.StableID at pairing; informational
    public var tailscaleNodeName: String?
}

public protocol PairedDeviceStore: Sendable {
    func load() throws -> [PairedDevice]
    func save(_ device: PairedDevice) throws          // insert or replace by fingerprint
    func remove(_ fingerprint: CertificateFingerprint) throws
}

public struct PairingOffer: Sendable, Equatable { public var token: PairingToken; public var expires: Date }
public enum PeerClass: Sendable, Equatable { case paired(PairedDevice), pairingCandidate, unknown }
public enum PairingFailure: String, Error, Sendable { case badToken, expired, tooManyAttempts, notPairing, full }

public actor PairingAuthority {
    public init(store: any PairedDeviceStore, now: @escaping @Sendable () -> Date = Date.init,
                makeToken: @escaping @Sendable () -> PairingToken = PairingToken.random) throws
    public var devices: [PairedDevice] { get }
    public nonisolated let changes: AsyncStream<[PairedDevice]>          // after pair, revoke, rename
    public var pairingOffer: PairingOffer? { get }                        // nil when no window is open

    public func beginPairing(lifetime: Duration = .seconds(120)) -> PairingOffer   // replaces an open window
    public func cancelPairing()
    public func classify(_ fingerprint: CertificateFingerprint?) -> PeerClass
    public func redeem(_ token: PairingToken, fingerprint: CertificateFingerprint, name: String, model: String,
                       node: TailscalePeer?) -> Result<PairedDevice, PairingFailure>
    public func revoke(_ fingerprint: CertificateFingerprint) throws
    public func noteConnected(_ fingerprint: CertificateFingerprint)
    /// For `TLSConfiguration.agent`. True for a paired fingerprint, or for any leaf while a window is open.
    public nonisolated var verifier: any PeerVerifier { get }
}
```

Token and rate rules:

| Rule | Value |
|---|---|
| Token | 16 bytes from the system CSPRNG; held in memory only; never logged; compared in constant time. |
| Lifetime | 120 s from `beginPairing`. The pairing window shows a countdown and a **New Code** button. |
| Single use | A successful `redeem` closes the window. So does closing the pairing window on the Mac, `cancelPairing`, **Disconnect All**, and turning Listening off. |
| Wrong token | Each wrong `redeem` counts; the **5th closes the window** (`tooManyAttempts`). The answer to a wrong token is delayed 1 s. A new window needs a click on the Mac, which is the real rate limit. |
| Unpaired connections | At most 2 at a time while a window is open; each must send `pairRequest` within 5 s or is closed. |
| Outside a window | An unknown certificate fails TLS. No application byte from it is parsed. |
| Paired devices | At most 16 (`full`). Pairing a fingerprint that is already paired replaces the record. |
| Refusal log | Refused handshakes are counted and logged at most once a minute (count, last address). |

### 3.4 Sessions (`RDSession`)

```swift
public struct AgentInfo: Sendable { public var id: String; public var name: String; public var addresses: [String]; public var hostName: String? }

public actor PairingResponder {                 // agent: serves one unpaired connection
    public init(connection: any TransportConnection, authority: PairingAuthority, agent: AgentInfo,
                node: TailscalePeer? = nil, timeout: Duration = .seconds(5))
    public func run() async -> Result<PairedDevice, PairingFailure>      // closes the connection itself
}

public enum PairingError: Error, Sendable, Equatable {
    case unreachable(String)            // could not connect: Tailscale off on the phone, Mac asleep, wrong network
    case agentIdentityMismatch          // the Mac that answered is not the one in the code
    case refused(PairResult.Failure)    // the Mac said no (expired, bad token, …)
    case timedOut
    case protocolError(String)
}
public struct DeviceInfo: Sendable { public var name: String; public var model: String; public var appVersion: String }

public enum PairingClient {             // client: the whole of §3.2 in one call
    public static func pair(
        with payload: PairingPayload, identity: TLSIdentity, device: DeviceInfo,
        makeTransport: @Sendable (TLSConfiguration) -> any Transport = { QUICTransport(tls: $0) },
        timeout: Duration = .seconds(10)
    ) async throws(PairingError) -> PairedHost
}
```

`PairingClient.pair` returns the `PairedHost` to store; it stores nothing itself. If the returned host has the
same `agentID` as a stored one, the app replaces that entry.

## 4. Mutual pinning and transport changes

### 4.1 Verifiers and configurations (`RDSecurity`)

```swift
public struct PinnedPeerVerifier: PeerVerifier {
    public init(fingerprints: Set<CertificateFingerprint>)
    public func verify(certificateChain: [Data]) async -> Bool      // the leaf's SHA-256 is in the set
}
extension TLSConfiguration {
    /// Client: present `identity`, trust exactly one agent certificate.
    public static func client(identity: TLSIdentity, pinning fingerprint: CertificateFingerprint) -> TLSConfiguration
    /// Agent: present `identity`, demand a client certificate, trust what `authority` trusts.
    public static func agent(identity: TLSIdentity, authority: PairingAuthority) -> TLSConfiguration
}
```

`QUICTransport.makeProtocol` already maps these: `tls.localIdentity`, `tls.certificateValidator` (which replaces
the system's trust evaluation, so no CA and no validity dates are involved) and `tls.peerAuthentication(.required)`
**[V: swiftinterface, both SDKs; run on macOS]**. That is the same hook as `sec_protocol_options_set_verify_block`
/ `sec_protocol_options_set_peer_authentication_required` in the C API **[V: headers]**; the Swift modifiers stay.

`InsecureAcceptAnyPeer` and `TLSConfiguration.insecure` become `@_spi(Insecure)`: tests import them explicitly,
and the apps stop using them (the self-tests and the loopback viewer switch to `EphemeralIdentityStore` with real
mutual pinning, step 19). A CI grep fails the build if `Apps/**` mentions `Insecure`.

### 4.2 `RDTransport` changes

| Change | Why |
|---|---|
| `TransportConnection.remoteAddress: String?` (IP literal, no port) | For the Tailscale source check and `whois`. QUIC: `NetworkConnection.remoteEndpoint` **[V: swiftinterface]**. In-memory: settable in `InMemoryTransport.Options`, along with the two `peerFingerprint`s. |
| `QUICListener` yields a connection only once it is `.ready`; one that fails first is dropped and counted (`TransportListener.refusedHandshakes: AsyncStream<String?>`, the remote address) | §2.3. The accept loop then only ever sees connections that passed the agent's verifier. |
| `TransportError.peerNotTrusted` | `connect` failed because **our** verifier said no (the transport knows: its validator returned false). Today this is a generic `connectFailed`. |
| `TransportError.rejectedByPeer` | The peer closed during or right after the handshake with a TLS alert. **[A]**: which `NWError` arrives has to be read in step 2. If it cannot be told apart from a plain loss, the session layer falls back to timing (§4.4). |

### 4.3 Admission on the agent (`RDSession`)

Every accepted connection goes through one function before anything else touches it:

```swift
public struct AdmissionPolicy: Sendable {
    public var requireTailscaleSource = true     // remoteAddress in 100.64.0.0/10 or fd7a:115c:a1e0::/48
    public var allowLocalPeers = false           // remoteAddress is one of this Mac's own addresses
    public var whois: WhoisMode = .enforceWhenAvailable        // .off | .enforceWhenAvailable | .required
    public var maxPairingConnections = 2
}
public enum Admission: Sendable {
    case session(PairedDevice, TailscalePeer?)
    case pairing(TailscalePeer?)
    case refused(RefusalReason)
}
public enum RefusalReason: String, Sendable {
    case noCertificate, notPaired, notTailscale, localPeer
    case whoisPeerNotFound, whoisDifferentUser, whoisUnavailable, tooManyPairingConnections
}
public actor AgentAdmission {
    public init(authority: PairingAuthority, whois: (any TailscaleWhois)?, policy: AdmissionPolicy = .init(),
                localAddresses: @escaping @Sendable () -> [String] = LocalInterfaces.allAddresses)
    public func admit(_ connection: any TransportConnection) async -> Admission
}
```

Order inside `admit`: fingerprint present → source address is Tailscale → not a local peer → `authority.classify`
(again, so a revoke between TLS and here wins) → `whois`. The app then does exactly one of: build an
`AgentSession` as today, run a `PairingResponder`, or `close(.unauthorized)`. `AgentSession` itself does not
change.

`allowLocalPeers` exists because a process on the Mac can reach the Mac's own Tailscale address **[V, run]**, and
`whois` on that address says "this Mac, your user". Refusing local peers closes that door for anything that
somehow got onto the paired list. Debug builds can turn it on (`-rd.allowLocalPeers YES`) so the iOS Simulator
can pair with the agent on the same Mac.

### 4.4 Client session

- `ClientSession.init(transport:endpoints:configuration:)` takes `[Endpoint]` and tries them in order (the
  Tailscale IPv4 address, then the MagicDNS name); the single-endpoint initializer stays as a convenience.
- `SessionEndReason` gains **`.notPaired`** (the agent refused our certificate: `rejectedByPeer`, or the
  connection closed before `helloAck` within 2 s of `.ready`) and **`.agentIdentityMismatch`** (`peerNotTrusted`).
  Both apps switch over `SessionEndReason` exhaustively, so step 13 lands together with a one-line `default`-free
  fix in each app, or the app engineer adds the two cases first.
- When a session is revoked mid-flight the agent sends `bye("revoked")`, then closes with `CloseCode.unauthorized`.

## 5. Tailscale

### 5.1 Finding the address (`RDTransport`)

```swift
public enum TailscaleAddress {
    public static func isTailscale(_ address: String) -> Bool        // 100.64.0.0/10 or fd7a:115c:a1e0::/48
}
public struct InterfaceAddress: Sendable, Equatable { public var interface: String; public var address: String; public var isIPv6: Bool }
public enum LocalInterfaces {
    public static func all() -> [InterfaceAddress]                   // getifaddrs
    public static func allAddresses() -> [String]
    /// Tailscale-range addresses on a `utun` interface, IPv4 first.
    public static func tailscale(from addresses: [InterfaceAddress] = all()) -> [InterfaceAddress]
}
```

This replaces `Apps/MacAgent/MacAgent/TailscaleAddresses.swift`, which matches 100.64.0.0/10 on any interface. The
`utun` requirement keeps out a carrier-NAT address on a tethered interface. On this Mac the address sits on a
`utun` with MTU 1280, point-to-point, netmask /32 **[V]**. If more than one `utun` carries such an address
(another VPN that uses the CGNAT range), the agent keeps only those that `tailscale status --json` lists in
`Self.TailscaleIPs` **[V: key exists]**; if the CLI is unavailable it takes the first and says so in the menu.

### 5.2 Binding, and what happens when Tailscale moves (`RDTransport`)

```swift
public actor ListenerSupervisor {
    public enum State: Sendable, Equatable {
        case stopped
        case waitingForTailscale                 // no Tailscale address on this Mac right now
        case listening(addresses: [String], port: UInt16)
        case failed(String)                      // e.g. port in use; retried
    }
    public init(transport: any Transport, port: UInt16 = Endpoint.defaultPort,
                addresses: @escaping @Sendable () -> [String],         // LocalInterfaces.tailscale().map(\.address)
                pollInterval: Duration = .seconds(5))
    public nonisolated let states: AsyncStream<State>
    public nonisolated let connections: AsyncStream<any TransportConnection>   // from whichever listener is up
    public func start()
    public func stop() async
    public func refresh() async          // the app calls this from an NWPathMonitor update
}
```

| Situation | Behaviour |
|---|---|
| Normal | One listener on `.address(<IPv4>, port: 7300)`. Bound that way, a connect to the Tailscale address works and a connect to `127.0.0.1` or the LAN address of the same port times out **[V, run with self-connects]**. A phone arriving through the tunnel is **[A]** until go/no-go B (step 6). |
| IPv6 | A second listener on the `fd7a:…` address when there is one. The bind succeeds **[V]**; reaching it could not be shown with a self-connect, so it is **[A]** and is dropped if step 6 shows it does not work. The QR code carries the IPv4 address, so nothing depends on it. |
| Tailscale not running at launch, or quit later | `waitingForTailscale`. A bind to an address the Mac does not have fails at once with `EADDRNOTAVAIL` (errno 49, under 1 ms) **[V, run]**. The supervisor polls every 5 s and on path changes. **It never falls back to `.any`.** |
| Address changes (node re-registered, another tailnet) | Old listeners stop, new ones start. Live sessions on the old address die with the interface. Paired phones try the MagicDNS name next (§4.4) and store the new address from then on. |
| Listening switched off | `stopped`, sessions closed, pairing window closed. |

"Listening" becomes a wish, not a state: the menu shows *Listening on 100.x.y.z*, *Waiting for Tailscale* or the
error. Whether it is on at launch is §10 Q4.

Tailscale ACL note for the README: QUIC needs only `udp:7300`; PLAN §3's `tcp:7300` is not needed.

### 5.3 `whois` (`RDSecurity`)

The agent is **not sandboxed** and has the hardened runtime **[V: build settings]**, so it can spawn a process
and read `/Library/Tailscale`. Two ways to ask, both tried on this Mac (Tailscale 1.104.5, the Standalone
variant):

| Route | Result | Verdict |
|---|---|---|
| **CLI**: `/Applications/Tailscale.app/Contents/MacOS/Tailscale whois --json <ip>` (what `/usr/local/bin/tailscale` wraps) | 20–30 ms. JSON with `Node.StableID`, `Node.ComputedName`, `Node.User`, `Node.Tags`, `UserProfile.ID`, `UserProfile.LoginName`. Unknown address: exit 1, "peer not found". **[V]** | **Used.** Documented, the same for every Tailscale variant that ships a CLI. |
| **LocalAPI**: `http://127.0.0.1:<port>/localapi/v0/whois?addr=<ip>:<port>`, port from the `/Library/Tailscale/ipnport` link, password from `/Library/Tailscale/sameuserproof-<port>` | 200 with the same JSON; 404 "no match"; 401 without the password. **[V]** | Not used in M3. The file layout is Tailscale-internal, differs per variant (App Store: inside its sandbox container; `tailscaled`: a unix socket) **[A]**, and the proof file is readable only by the `admin` group **[V]**. |

```swift
public struct TailscalePeer: Sendable, Equatable { public var nodeID: String; public var nodeName: String; public var userID: Int64; public var tags: [String] }
public struct TailscaleSelf: Sendable, Equatable { public var userID: Int64; public var addresses: [String]; public var dnsName: String?; public var running: Bool }
public enum WhoisResult: Sendable, Equatable { case peer(TailscalePeer), notFound, unavailable(String) }

public protocol TailscaleWhois: Sendable {
    func whois(address: String) async -> WhoisResult
    func status() async -> TailscaleSelf?
}
public enum TailscaleJSON {                                  // pure; tested with fixtures of made-up data
    public static func parseWhois(_ data: Data) throws -> TailscalePeer
    public static func parseStatus(_ data: Data) throws -> TailscaleSelf
}
#if os(macOS)
public struct TailscaleCLI: TailscaleWhois {                 // Process, 2 s timeout, 60 s cache per address
    public init(executable: URL? = nil)                      // default: the app bundle, then /usr/local/bin, then /opt/homebrew/bin
}
#endif
```

**The check:** the peer's `Node.User` equals the Mac's own `Self.UserID`, and the node has no tags. This is what
`whois` adds on top of pinning: a device of **another user** that can reach the Mac (a shared node, a too-wide
ACL) is refused even during a pairing window, and even with a stolen paired key it would have to come from one
of the owner's own nodes. The node ID and name are stored with the paired device and shown; a paired phone that
later arrives from a different node is logged, not refused (the certificate is the device's identity).

**Failing open or closed:**

| `whois` says | `.enforceWhenAvailable` (proposed default) | `.required` |
|---|---|---|
| Same user | Admit | Admit |
| Different user, tagged node, or peer not found | **Refuse** | **Refuse** |
| Cannot run: no CLI, timeout, output that does not parse | **Admit**, log `whoisUnavailable`, warning line in the menu | **Refuse** |

The reason for the default: the other three layers (Tailscale-only bind, source-address check, pinned mutual
TLS) still hold, while a Tailscale update that changes the CLI's output would otherwise lock the owner out of
the Mac at exactly the moment it cannot be fixed, remotely. This is the owner's call (§10 Q2).

The login name is never logged or stored; only the user-ID comparison, the node name and the node ID are.

## 6. Storage

| What | Where | Why |
|---|---|---|
| **Mac** private key + certificate | Keychain (§2.4): data-protection Keychain with the entitlement, else login keychain | The key is the Mac's identity to every phone. |
| **Mac** paired devices | Keychain, one generic-password item per device: service `com.malcomjones.remotedesktop.agent.paired`, account = fingerprint hex, value = `PairedDevice` JSON. Same keychain choice as the key. `KeychainPairedDeviceStore(service:dataProtectionKeychain:)`. | This list **is** the authorization database. In a plain file, any process running as the user could add a fingerprint and ride on the agent's Screen Recording and Accessibility grants. |
| **Mac** agent ID, Listening wish, Allow Control, whois mode | `UserDefaults` | Not security-relevant on their own. |
| **Mac** connection log | `~/Library/Application Support/RemoteDesktopAgent/connections.log`, mode 0600 | §7. |
| **iOS** private key + certificate | Keychain, Secure Enclave (§2.4), default access group | |
| **iOS** paired hosts | `Application Support/hosts.json`, excluded from backup, `FileProtectionType.completeUntilFirstUserAuthentication`. `FilePairedHostStore(url:)`. | Fingerprints and addresses are not secret, the app sandbox protects the file's integrity, and it changes on every connect (`lastConnectedAt`). Excluded from backup because the key does not restore, so restored entries would all be dead. |

```swift
public struct PairedHost: Sendable, Codable, Equatable, Identifiable {
    public var id: String                    // the agent's ID from pairResult
    public var name: String
    public var addresses: [String]           // tried in order: Tailscale IPv4, MagicDNS name
    public var port: UInt16
    public var fingerprint: CertificateFingerprint
    public var pairedAt: Date
    public var lastConnectedAt: Date?
    public var needsPairing: Bool            // set after `.notPaired` or `.agentIdentityMismatch`
    public var endpoints: [Endpoint] { get }
}
public protocol PairedHostStore: Sendable {
    func load() throws -> [PairedHost]
    func save(_ host: PairedHost) throws     // insert or replace by id
    func remove(_ id: String) throws
}
```

`InMemoryPairedDeviceStore` and `InMemoryPairedHostStore` exist for tests and previews.

**Keychain access groups.** M3 uses only each app's default group and shares nothing between the two apps (they
are on different devices). Two things would need entitlement or signing changes and are **not decided here**:

1. The Mac's data-protection Keychain (Secure Enclave key, access-group isolation for the paired list): a
   `MacAgent.entitlements` with `keychain-access-groups = $(AppIdentifierPrefix)com.malcomjones.remotedesktop.agent`,
   `CODE_SIGN_ENTITLEMENTS` in both configurations of the Mac project, and therefore a provisioning profile
   (automatic signing creates a development one; the notarized Developer ID build of M11 needs its own). §10 Q1.
2. A group shared with a future iOS share extension (M11). Not needed now; noted so the item names above do not
   have to change (they are per-service, so adding `kSecAttrAccessGroup` later is a migration of three items).

iOS needs no change: an iOS app's default Keychain access group is its application identifier **[A]**.

## 7. Apps

### 7.1 Mac agent

`DevIdentityStore.swift` and `TailscaleAddresses.swift` are deleted; the old `dev-identity.p12` is removed from
Application Support on first launch. `AgentController.start()` becomes:

```swift
let identity = try KeychainIdentityStore(service: "com.malcomjones.remotedesktop.agent.identity",
                                         dataProtectionKeychain: hasKeychainEntitlement,
                                         accessibility: .afterFirstUnlockThisDeviceOnly).loadOrCreate(commonName: "rd-agent")
let authority = try PairingAuthority(store: KeychainPairedDeviceStore(…))
let supervisor = ListenerSupervisor(transport: QUICTransport(tls: .agent(identity: identity.tls, authority: authority)),
                                    addresses: { LocalInterfaces.tailscale().map(\.address) })
let admission = AgentAdmission(authority: authority, whois: TailscaleCLI(), policy: policy)
for await connection in supervisor.connections {
    Task {
        switch await admission.admit(connection) {
        case .session(let device, let node): await serve(connection, device: device, node: node)    // AgentSession, as today
        case .pairing(let node):             await pair(connection, node: node)                      // PairingResponder
        case .refused(let reason):           log(.refused(reason, …)); await connection.close(.unauthorized)
        }
    }
}
```

Menu, top to bottom:

| Item | Behaviour |
|---|---|
| Status line | *Connected: Malcom's iPhone* (the **paired** name, not the one in `Hello`) with elapsed time · *Listening on 100.x.y.z* · *Waiting for Tailscale* · error. The menu-bar symbol already changes while a viewer is connected. |
| Warning lines | *Identity check unavailable* (whois could not run) · *Key stored in software* (only if Q1 = yes and it still fell back). |
| **Listening** | The M1 toggle, without "(no authentication until M3)". |
| **Allow Control** | Unchanged. |
| **Pair New Device…** | Opens the pairing window: QR code, countdown, **New Code**, **Copy Code** (§10 Q5), the agent's short fingerprint. Calls `beginPairing()` on open and `cancelPairing()` on close. On success it shows "Paired with *name*" and closes. |
| **Paired Devices ▸** | One submenu per device: name, model, paired date, last connected, short fingerprint, **Revoke…** (confirmation alert). Revoke calls `authority.revoke`; the controller listens to `authority.changes` and stops the live session if its device is gone. |
| **Disconnect All** | Enabled while anyone is connected or a pairing window is open. Stops every session and cancels pairing. Whether it also switches Listening off is §10 Q3. |
| **Show Connection Log** | Reveals `connections.log` in Finder. |
| Permissions, Quit | Unchanged. The "Copy 100.x.y.z:7300" items go away (the QR code replaces them). |

A user notification on connect (PLAN §4.4, "optional") is one `UNUserNotificationCenter` call behind a toggle,
off by default; it is the last Mac step and can slip without blocking M3.

### 7.2 iOS client

- **`HostsView` becomes the paired-hosts list.** Rows: name, address, "last connected", a *Pair again* badge when
  `needsPairing`. Tap connects; swipe to **Forget** (removes the entry; the Mac still lists the phone until it is
  revoked there, which the confirmation says). Empty state: "Scan the code in the Mac agent's menu › Pair New
  Device…". The 30 fps toggle and protocol version move to a small settings section.
- **Add Mac** presents `DataScannerViewController` (VisionKit **[V: in the iOS 27.2 SDK]**) for
  `.barcode(symbologies: [.qr])`, feeds the first string that parses as a `PairingPayload` to
  `PairingClient.pair`, saves the returned host and connects. Needs
  `INFOPLIST_KEY_NSCameraUsageDescription` in **both configurations of the iOS `project.pbxproj`** (step 18).
- **Paste fallback:** a "Paste Code" button reads the pairing text from the clipboard. This is how the Simulator
  pairs (no camera, no Secure Enclave → software key), plus `-rd.pair <text>` as a launch argument in debug.
- **`SessionModel.connect(to host: PairedHost, fps:)`** replaces `connect(host:port:fps:)`:
  `QUICTransport(tls: .client(identity: identity, pinning: host.fingerprint))`, `endpoints: host.endpoints`.
  On `.notPaired` or `.agentIdentityMismatch` it sets `needsPairing` and the session screen says which:
  "This Mac no longer accepts this device. Pair again." / "This is not the Mac you paired with."
  The identity is loaded once at launch (`KeychainIdentityStore(… accessibility: .whenUnlockedThisDeviceOnly)`).
- `@AppStorage("rd.host")` / `rd.port` and the `-rd.host` argument are removed.

### 7.3 Logging (`RDSession`)

```swift
public enum ConnectionEvent: Sendable, Equatable, Codable {
    case listening(addresses: [String], port: UInt16)
    case notListening(reason: String)
    case refused(reason: RefusalReason, address: String?, fingerprint: String?)   // short fingerprint
    case refusedHandshakes(count: Int, lastAddress: String?)                      // at most one a minute
    case pairingOpened, pairingClosed(reason: String)
    case paired(device: String, fingerprint: String, node: String?)
    case pairingFailed(reason: PairingFailure, address: String?)
    case sessionStarted(device: String, address: String?, node: String?)
    case sessionEnded(device: String, reason: String, seconds: Int)
    case revoked(device: String)
    case disconnectedAll
}
public actor ConnectionLog {
    public init(fileURL: URL?, capacity: Int = 200, maxFileBytes: Int = 512 * 1024)   // nil = memory only
    public func record(_ event: ConnectionEvent)
    public var recent: [(date: Date, event: ConnectionEvent)] { get }
}
```

The type is the policy: there is no case that can carry a key, text, clipboard data, a token or a pairing code,
and the file is written only from these values (JSON lines, mode 0600, one rotation). `os.Logger` gets the same
lines. The M2 `log.notice("event … \(event)")` in `AgentController.handle` is replaced by this; its "N input
events" count stays out of the file. The iOS app logs to `os.Logger` only.

## 8. Testing

### 8.1 `swift test` (no devices, no Keychain writes)

| Area | Tests |
|---|---|
| `PairingPayload`, `PairingToken`, fingerprint coding | Round trip; every field missing or malformed; wrong version; over-long input; unknown keys ignored; fuzz (random bytes and mutated valid payloads never crash, never parse to a different token). |
| `CertificateFactory`, `TLSIdentity.make` | The certificate parses with `X509` and with `SecCertificateCreateWithData`; fields as in §2.2; `make` fails for a key that does not match. Software keys, in memory. |
| `PinnedPeerVerifier` | Leaf in the set / not in the set / empty chain. |
| `PairingAuthority` | With a fake clock and fixed tokens: expiry at 120 s; single use; 5 wrong tokens close the window; a new window replaces the old token; `classify` for paired / window open / closed; replace on re-pair; cap of 16; revoke; `changes` emits; the verifier follows all of it. |
| `PairingCodec` | Wire shape pinned by sorted-key JSON; unknown type decodes to `.unknown`. |
| Pairing over `InMemoryTransport` | `PairingClient` ↔ `PairingResponder`: success, wrong token, expired, too many attempts, no request within the timeout, second unpaired connection, payload over 1 KiB. `InMemoryTransport` gains settable `peerFingerprint` and `remoteAddress` per side. |
| `AgentAdmission` | Every row of the order in §4.3 with a fake `TailscaleWhois`: the three whois outcomes × the three modes; non-Tailscale source; local peer; revoked between TLS and admit. |
| `TailscaleAddress`, `LocalInterfaces.tailscale(from:)` | Range edges (100.63.255.255, 100.64.0.0, 100.127.255.255, 100.128.0.0; `fd7a:115c:a1e0::/48`), non-`utun` interfaces, garbage. |
| `TailscaleJSON` | Fixtures with made-up names and IDs: user, tagged node, missing fields, a non-JSON "peer not found". |
| `ListenerSupervisor` | Fake address source + `InMemoryTransport`: waits, starts, rebinds on change, stops when the address goes, never asks for `.any`. |
| `ConnectionLog` | Ring size, rotation, file mode, JSON lines decode back. |
| **QUIC loopback, real TLS** (`QUICLoopbackTests`, as in M1 §6.2) | Mutual pin with software keys; wrong agent pin → `peerNotTrusted`; unknown client and certificate-less client → never yielded by the listener, client ends `.notPaired`; full pairing then a normal `ClientSession`/`AgentSession` handshake on the same listener; revoke closes the live session. One test with a non-permanent **Secure Enclave** key, skipped when `SecureEnclave.isAvailable` is false (CI runners) **[V: works unsigned on this Mac]**. |

Not in `swift test`: anything that writes to a real Keychain. `KeychainIdentityStore` and
`KeychainPairedDeviceStore` have tests that run only with `RD_KEYCHAIN_TESTS=1` (they create and delete items
under a `…tests.<uuid>` service), because an unsigned test binary cannot use the data-protection Keychain
(`-34018` **[V]**) and would litter the login keychain.

### 8.2 Needs the apps or devices

| Check | Where |
|---|---|
| **Go/no-go A (step 4):** `IdentitySelfTest` — create the Keychain identity, then run listener + client in-process on 127.0.0.1 with it on both sides. Proves Secure Enclave key → `SecIdentityCreate` → TLS 1.3 client *and* server auth. | iPhone (debug button), Mac (`-rd.identitySelfTest YES`), Simulator (expects `software`) |
| **Go/no-go B (step 6):** agent bound to the Tailscale address only; the phone still connects (M2 build); the LAN address and 127.0.0.1 do not; quit and restart Tailscale, toggle it on the phone. | Mac + iPhone |
| Pairing end to end by camera; expired code; code scanned twice; second phone during a window. | Mac + iPhone (+ iPad) |
| Revoke while connected; Disconnect All; reconnect after revoke shows "Pair again". | Mac + iPhone |
| Locked Mac: connect and unlock from the phone (the key must be usable after first unlock). | Mac + iPhone |
| `whois`: normal; with the CLI path made invalid (warning + admitted, or refused in `.required`). A second-user device, if one is available. | Mac + iPhone |
| Simulator pairing by paste against the local agent with `-rd.allowLocalPeers YES`. | Mac only |
| Keychain items survive an app update; TCC grants survive the entitlement change (Q1). | Mac |

## 9. Threat model

**Protects against**

| Attacker | Stopped by |
|---|---|
| Anyone on the same Wi-Fi or the internet | The port does not exist outside the Tailscale interface; WireGuard underneath. |
| Another device on the tailnet (a compromised machine of yours, a node shared by someone else) | No paired certificate → TLS fails. Another user → `whois` refuses even during pairing. |
| Someone who guesses or sprays pairing tokens | 128-bit token, 120 s, 5 tries, a window only after a click on the Mac. |
| Someone in the path between phone and Mac | TLS 1.3 with both ends pinned to exact certificates; no CA to subvert. |
| A lost or sold phone | **Revoke** on the Mac. On the phone the key is in the Secure Enclave, not in a backup, and usable only while unlocked. |
| A copied iOS backup or a restored phone | Key is `ThisDeviceOnly`; the hosts file is excluded from backup. |
| Reading what was typed, from the logs | Logs cannot contain content (§7.3). |

**Does not protect against (deliberately, in M3)**

- **Malware running as the owner on the Mac.** It can already see and do what the owner can. M3 only makes sure
  the agent does not hand it *more* (the paired list is in the Keychain, local peers are refused). It could
  still read a software key from the login keychain after a Keychain prompt, or simply drive the unlocked Mac.
- **Someone holding the unlocked, paired phone.** No Face ID gate on connect in M3 (§10 Q7).
- **Someone who photographs the QR code within its 120 s** and is on the tailnet as the owner's user. They pair
  first; the owner's own scan then fails with `badToken` and the unexpected device is visible under Paired
  Devices. No confirm-on-Mac step (it could be added in `PairingResponder` without a wire change).
- **A compromised Tailscale account or coordination server.** Pinning still holds; `whois` then proves nothing.
- **Denial of service** from a tailnet peer flooding handshakes. Refusals are cheap and rate-logged; no ban list.
- **Certificate rotation or expiry.** Certificates live until the identity is deleted. No rotation protocol.
- **Telling the phone it was revoked.** It finds out at the next connect.
- **Reboot with FileVault, launch at login** (M11): no user session, no agent, nothing to secure yet.
- A registered `rdpair:` URL scheme, pairing over anything but the QR/paste text, multiple viewers.

## 10. Open questions for the owner

**Answered by the owner on 2026-12-02:**

| Q | Answer |
|---|---|
| 1 | **Yes**: add the Keychain entitlement; the Mac key lives in the Secure Enclave. Step 20 moves ahead of step 4's Mac half. |
| 2 | **Allow and warn**, with a "Require Tailscale identity check" switch. |
| 3 | **Yes**: Disconnect All also switches Listening off. |
| 4 | **Remember the switch**, on by default once a device is paired. |
| 5 | **Release too** (not the recommendation): Copy Code ships in release builds as an accessibility fallback. The pairing window should clear the pasteboard when the code expires or pairing ends, if the pasteboard still holds that code. |
| 6 | **Yes**: commit both `Package.resolved` files via a `.gitignore` exception. |
| 7 | **Not in M3.** |

The questions as asked:

1. **Mac: add a Keychain entitlement so the agent's key can live in the Secure Enclave?**
   - **(a) Yes (recommended).** Adds `MacAgent.entitlements` (`keychain-access-groups`) and a provisioning
     profile to the Mac target. Key cannot be extracted; the paired list is isolated per app. Costs: the Mac
     target now needs a profile to launch (automatic signing makes it; M11's Developer ID build needs one too),
     and it is a signing change to an app with TCC grants (expected to survive, **[A]**).
   - (b) No. Software P-256 key and paired list in the login keychain, guarded by the code-signature access list.
     No signing change. The package supports both, chosen at run time.
   - This must be answered **before step 4's Mac half and before the first real pairing**: switching later
     changes the Mac's certificate and every phone has to pair again.
2. **`whois` when it cannot run** (CLI missing, timeout, unparsable): **(a) allow and warn (recommended)**, with a
   "Require Tailscale identity check" switch for (b); or (b) refuse by default. A definite "different user" or
   "peer not found" refuses either way.
3. **"Disconnect All":** **(a) also switch Listening off (recommended** — it is the panic button, and a paired
   device could otherwise reconnect at once); or (b) only drop current sessions and the pairing window.
4. **Listening at launch:** **(a) remember the switch, on by default once a device is paired (recommended)**; or
   (b) keep M1's "always off at launch". Launch at login itself stays in M11.
5. **"Copy Code" in the pairing window** (the paste fallback): **(a) debug builds only (recommended)** — the
   token would otherwise sit on the clipboard, and Universal Clipboard, for up to 120 s; or (b) in release too,
   as an accessibility fallback for a broken camera.
6. **Commit `Package.resolved`** (the package's and the workspace's) via a `.gitignore` exception, so
   `swift-crypto` and friends are pinned: **(a) yes (recommended)**; or (b) leave them ignored and rely on the
   `exact:` pins of the two direct dependencies.
7. **Face ID / passcode before connecting on the phone:** **(a) not in M3 (recommended)**, revisit with M11
   hardening as an app-level `LAContext` gate; or (b) add it now as a setting (one [ios-app] step, no package work).

## 11. What was verified, and how

**Read in the Xcode 27.2 SDK headers / swiftinterfaces (macOS 27.2 and iOS 27.2):** `SecIdentityCreate` public on
both; `SecIdentityCreateWithCertificate` macOS-only; `sec_identity_create`,
`sec_identity_create_with_certificates`; `sec_protocol_options_set_verify_block`, `_set_local_identity`,
`_set_peer_authentication_required`, `_set_min_tls_protocol_version`; `kSecAttrTokenIDSecureEnclave`,
`kSecUseDataProtectionKeychain`, `kSecAttrAccessControl`, `kSecAccessControlPrivateKeyUsage`,
`kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly`; no `kSecAttrTokenOID`; Network's `QUIC.tls.localIdentity`,
`.certificateValidator`, `.peerAuthentication`, `NWParametersBuilder.localEndpoint` / `.requiredInterface`,
`NetworkConnection.remoteEndpoint`; `CIFilter.qrCodeGenerator`; `DataScannerViewController`. The Mac target's
build settings: not sandboxed, hardened runtime, no entitlements file. The iOS target: no entitlements file,
generated Info.plist.

**Run on this Mac** (throwaway SwiftPM packages outside the repo, one of them depending on `RemoteDesktopKit` by
path and using its `QUICTransport` unchanged):

- The four TLS cases in §2.3, including Secure Enclave keys on both ends.
- `swift-certificates` 1.21.2: resolve, build for macOS and for iOS, make the §2.2 certificate with a software
  and with a Secure Enclave `SecKey`, parse it back, hand it to `SecIdentityCreate`.
- Permanent Secure Enclave key from an unsigned tool: `-34018`. The `"toid"` round trip (rejected, §2.4).
- Listener bound to the Tailscale IPv4 address: reachable there, not on 127.0.0.1 or the LAN address. Bound to
  an address the Mac lacks: `EADDRNOTAVAIL` at once. `.any` control: reachable on all three.
- `tailscale whois --json` and `tailscale status --json` (shape and timing), and the LocalAPI over HTTP.

**Not verified (all [A] above):** anything on iOS hardware (Secure Enclave key creation with access control, the
TLS handshake with it, the default access group, Keychain items surviving a reinstall); the Mac's
data-protection Keychain with the entitlement, and TCC grants surviving that signing change; the login-keychain
access list across rebuilds; a phone reaching a listener bound to the Tailscale address through the tunnel, and
the IPv6 listener; which `NWError` a refused client sees; Xcode resolving the package's remote dependencies in
the workspace and on CI; the App Store and `tailscaled` variants of Tailscale. Steps 2, 4, 6 and 21 settle them.

## 12. Implementation steps

Paths are relative to `tools/remote-desktop/`. `Kit/` = `Packages/RemoteDesktopKit/`, `Agent/` =
`Apps/MacAgent/MacAgent/`, `iOS/` = `Apps/iOS/RemoteDesktop/`. Both Xcode projects use synchronized folders, so
new source files need no project edits. Each step leaves `swift test` green and both apps building.

**Split:** [package] steps are the architect's; [mac-app] and [ios-app] steps are the app engineer's. §2–§7 are
the API contract: app work on steps 15–19 can start against those signatures as soon as steps 1, 7 and 8 have
merged (the types exist; `InMemory…` stores and `EphemeralIdentityStore` stand in for the rest in previews).

**Project file edits:** M3 adds **no package product**, so there is nothing to mirror from the `RDSession` /
`RDInput` entries (`PBXBuildFile`, the Frameworks phase, `packageProductDependencies`,
`XCSwiftPackageProductDependency`). The only `project.pbxproj` edits are: step 18 (iOS, camera usage string) and
step 20 (Mac, `CODE_SIGN_ENTITLEMENTS`, only if Q1 = yes). Step 1 changes `Package.swift` and, if Q6 = yes,
`.gitignore`.

| # | Tag | Step | Files |
|---|---|---|---|
| 1 | [package] | Add `swift-certificates` + `swift-asn1`. `CertificateFactory.selfSigned`, `TLSIdentity.make(certificateDER:privateKey:)`, `EphemeralIdentityStore`, `KeyProtection`, `DeviceIdentity`, `IdentityStore`. `CertificateFingerprint`: `Codable`, base64url, `shortDescription`. `PinnedPeerVerifier`, `TLSConfiguration.client`; `InsecureAcceptAnyPeer` → `@_spi(Insecure)`. | `Kit/Package.swift`; `Kit/Sources/RDSecurity/CertificateFactory.swift`, `IdentityStore.swift`, `TLSIdentity.swift`, `CertificateFingerprint.swift`, `PeerVerifier.swift`; `Kit/Tests/RDSecurityTests/` |
| 2 | [package] | Transport: listener yields only `.ready` connections + `refusedHandshakes`; `remoteAddress`; `peerNotTrusted` / `rejectedByPeer` (read the real `NWError`s here); `InMemoryTransport` peer identity and address. Loopback mTLS tests of §8.1 that need no pairing. | `Kit/Sources/RDTransport/QUICTransport.swift`, `Transport.swift`, `InMemoryTransport.swift`; `Kit/Tests/RDTransportTests/QUICLoopbackTests.swift` |
| 3 | [package] | `KeychainIdentityStore` (the three paths of §2.4) and `IdentitySelfTest.run(_ identity:) async -> IdentitySelfTest.Report` (in-process loopback mTLS; reports protection, handshake time, failure text). Gated Keychain tests. | `Kit/Sources/RDSecurity/KeychainIdentityStore.swift`, `Keychain.swift`; `Kit/Sources/RDSession/IdentitySelfTest.swift`; tests |
| 4 | [ios-app] [mac-app] | **Go/no-go A.** Debug-only: a "Identity Self-Test" row at the bottom of `HostsView`, and `-rd.identitySelfTest YES` on the agent (writes the report to `selftest.log`). Run on iPhone, Simulator and Mac. **Expected: iPhone `secureEnclave` + pass.** If the phone fails with the Secure Enclave, `preferSecureEnclave: false` there and note it in §13. Needs Q1 answered for the Mac half. | `iOS/HostsView.swift`; `Agent/MacAgentApp.swift` |
| 5 | [package] | `TailscaleAddress`, `LocalInterfaces`, `ListenerSupervisor`. | `Kit/Sources/RDTransport/TailscaleAddress.swift`, `LocalInterfaces.swift`, `ListenerSupervisor.swift`; tests |
| 6 | [mac-app] | **Go/no-go B.** `AgentController` listens through `ListenerSupervisor` on the Tailscale address, still with the M2 insecure TLS, and shows the supervisor state. Delete `TailscaleAddresses.swift`. Check with the M2 iPhone build: connects over Tailscale; LAN address refused; Tailscale off/on recovers; IPv6 yes or no. If binding to the address does not accept tunnel traffic: bind `.any` + `requiredInterface(utun)` **[V: modifier exists]**, else `.any` with the §4.3 source check as the only filter, and record it in §13. | `Agent/AgentController.swift`, `AgentModel.swift`, `MacAgentApp.swift` |
| 7 | [package] | `PairingToken`, `PairingPayload` (codec + errors). | `Kit/Sources/RDSecurity/PairingPayload.swift`; `Kit/Tests/RDSecurityTests/PairingPayloadTests.swift`, `PairingPayloadFuzzTests.swift` |
| 8 | [package] | `PairedDevice`, `PairedHost`, the two store protocols, in-memory stores, `FilePairedHostStore`, `KeychainPairedDeviceStore`. | `Kit/Sources/RDSecurity/PairedDevice.swift`, `PairedHost.swift`, `PairedStores.swift`; tests |
| 9 | [package] | `PairingAuthority` with every rule of §3.3; `TLSConfiguration.agent`. | `Kit/Sources/RDSecurity/PairingAuthority.swift`; `Kit/Tests/RDSecurityTests/PairingAuthorityTests.swift` |
| 10 | [package] | `StreamKind.pairing`, `PairingMessage`, `PairingCodec`; `PairingResponder`, `PairingClient`, `AgentInfo`, `DeviceInfo`, `PairingError`. In-memory and QUIC loopback pairing tests. | `Kit/Sources/RDProtocol/StreamKind.swift`, `PairingMessage.swift`; `Kit/Sources/RDSession/PairingResponder.swift`, `PairingClient.swift`; tests |
| 11 | [package] | `TailscalePeer`, `TailscaleSelf`, `TailscaleWhois`, `TailscaleJSON`, `TailscaleCLI` (macOS). | `Kit/Sources/RDSecurity/TailscaleWhois.swift`, `TailscaleCLI.swift`; `Kit/Tests/RDSecurityTests/TailscaleJSONTests.swift` + fixtures |
| 12 | [package] | `AdmissionPolicy`, `AgentAdmission`, `RefusalReason`; `ConnectionEvent`, `ConnectionLog`. | `Kit/Sources/RDSession/AgentAdmission.swift`, `ConnectionLog.swift`; tests |
| 13 | [package] | `ClientSession(endpoints:)`; `SessionEndReason.notPaired`, `.agentIdentityMismatch`; `bye("revoked")` + `.unauthorized` on the agent side (`AgentSession.stop(reason:code:)`). Lands with a two-line fix to each app's `switch` over `SessionEndReason`. | `Kit/Sources/RDSession/ClientSession.swift`, `AgentSession.swift`, `VideoSource.swift`; `Kit/Tests/RDSessionTests/` |
| 14 | [mac-app] | Agent goes secure: `KeychainIdentityStore`, `PairingAuthority`, `.agent` TLS, `AgentAdmission` with `TailscaleCLI`, `ConnectionLog`; the accept loop of §7.1; revoke stops the live session; delete `DevIdentityStore.swift` and the old `.p12`. Until step 16 lands, pairing is exercised with `PairingClient` from the loopback viewer. | `Agent/AgentController.swift`, `AgentModel.swift`; delete `Agent/DevIdentityStore.swift` |
| 15 | [mac-app] | Pairing window (QR from `PairingPayload.text`, countdown, New Code, result), **Pair New Device…**, **Paired Devices ▸** with Revoke, **Disconnect All**, status and warning lines, **Show Connection Log**; Listening per Q4. | `Agent/PairingWindow.swift`, `QRCodeImage.swift`, `MacAgentApp.swift`, `AgentModel.swift` |
| 16 | [ios-app] | Identity at launch; `HostsView` as the paired-hosts list on `FilePairedHostStore`; `SessionModel.connect(to:fps:)` with `.client` TLS and endpoints; `needsPairing` handling and the two messages; remove `rd.host` / `rd.port`. | `iOS/HostsView.swift`, `HostStore.swift`, `SessionModel.swift`, `SessionView.swift`, `RemoteDesktopApp.swift` |
| 17 | [ios-app] | **Add Mac** by paste (and `-rd.pair`): `PairingClient.pair`, progress and the `PairingError` messages. This makes the Simulator able to pair with the local agent (`-rd.allowLocalPeers YES`). | `iOS/AddHostView.swift`, `HostsView.swift` |
| 18 | [ios-app] | QR scanner with `DataScannerViewController`; camera-denied state falls back to paste. **Edits `Apps/iOS/RemoteDesktop.xcodeproj/project.pbxproj`:** `INFOPLIST_KEY_NSCameraUsageDescription` in Debug and Release. | `iOS/QRScannerView.swift`, `AddHostView.swift`; `Apps/iOS/RemoteDesktop.xcodeproj/project.pbxproj` |
| 19 | [mac-app] | Self-tests and the loopback viewer use `EphemeralIdentityStore` + their own in-memory `PairingAuthority` (mutual pinning on loopback, `requireTailscaleSource: false`). No `Insecure` left in `Apps/**`; add the CI grep. | `Agent/LoopbackViewer.swift`, `InputSelfTest.swift`; `.github/workflows/remote-desktop.yml` |
| 20 | [mac-app] | **Only if Q1 = yes** (and then before step 4's Mac half): `MacAgent.entitlements`, `CODE_SIGN_ENTITLEMENTS` in Debug and Release. **Edits `Apps/MacAgent/MacAgent.xcodeproj/project.pbxproj`.** Check the agent still launches from `~/Applications` and keeps its Screen Recording and Accessibility grants. | `Agent/MacAgent.entitlements`; `Apps/MacAgent/MacAgent.xcodeproj/project.pbxproj` |
| 21 | [ios-app] [mac-app] | Device acceptance (§8.2), optional connect notification, then docs: README (pairing steps, no more "no authentication" warning, ACL note), PLAN decisions log and status, §13 here. | `README.md`, `docs/PLAN.md`, `docs/M3-DESIGN.md` |

Order that matters: 1 → 2 → 3 → **4** and 5 → **6** are the two go/no-go gates and come first because they are
the only places a platform can say no. Steps 7–13 are independent of the gates' outcome (a "no" changes which
key path or which binding is used, not the API). Steps 14–15 and 16–18 are the two app tracks and can run in
parallel once 7–10 and 13 are in.

## 13. Implementation notes and deviations

Recorded as the steps land. **[V]** here means run in `swift test` on this Mac (macOS 27.2, Apple silicon).

### Step 1 — certificates, identity, pinning

- As designed. `TLSIdentity.make` compares the certificate's public key with the private key's itself and throws
  `.keyDoesNotMatchCertificate`; it does not rely on `SecIdentityCreate` returning `nil` **[V]**.
- `IdentityStoreError` (not spelled out in §2.4): `keychain(status:operation:)`, `keyGenerationFailed`,
  `certificate`, `identity`, `inconsistent`. `DeviceIdentity.fingerprint` is a convenience for `tls.certificateFingerprint`.
- `InsecureAcceptAnyPeer` / `TLSConfiguration.insecure` went `@_spi(Insecure)` in this step, so until steps 14, 16
  and 19 the apps import them with `@_spi(Insecure) import RDSecurity`.
- Q6: the package's `Package.resolved` is committed. The workspace's
  (`RemoteDesktop.xcworkspace/xcshareddata/swiftpm/Package.resolved`) is un-ignored and is committed once Xcode
  has written it.

### Step 2 — transport

- **The listener hands out only finished handshakes [V].** A server-side `NetworkConnection` does not move until
  something uses it, so the listener wraps it at once (which starts it) and waits for `.ready` before yielding;
  `QUICOptions.acceptTimeout` (10 s) bounds the wait. A refused or certificate-less client is never yielded and
  its address arrives on `TransportListener.refusedHandshakes` **[V]**.
- **`peerNotTrusted` [V]:** thrown by `connect` when our own verifier said no (was `connectFailed`).
- **`rejectedByPeer` cannot be detected (deviation from §4.2, as its [A] allowed).** The errors read on loopback:
  the agent's side fails with `NWError.tls(-9808)` (unknown certificate) or `POSIX 53 ECONNABORTED` (no
  certificate); the **client** reaches `.ready` and then fails with `POSIX 57 ENOTCONN`, exactly what it sees
  for any close by the peer, `close(.busy)` included. So `QUICTransport` never throws `rejectedByPeer` (the case
  stays for transports that can tell), and `ClientSession` uses the timing rule of §4.4 (step 13).
- `remoteAddress` **[V]** on both sides of a loopback connection (`127.0.0.1`); IPv4-mapped IPv6 is reported as
  IPv4, and an interface scope is dropped.
- `InMemoryTransport.Options` gained `clientFingerprint`, `agentFingerprint`, `clientAddress`, `agentAddress`, and
  `InMemoryTransport.with(_:)` returns a transport that reaches the same listeners with other options (so two
  different "devices" can connect to one listener in a test).
- Secure Enclave keys (non-permanent) as server and client identity over QUIC: in `swift test`, skipped where
  there is no Secure Enclave **[V]**.

### Step 3 — Keychain identity, self-test

- `KeychainIdentityStore` implements the three paths of §2.4. Path 3 (software key as a generic password in the
  login keychain) ran from the unsigned test binary with `RD_KEYCHAIN_TESTS=1` **[V]**: create, reload, re-issue a
  lost certificate, delete. Paths 1 and 2 need the entitlement (Mac) or a device (iOS) and stay **[A]** until
  go/no-go A; their test (`dataProtectionKeychainRoundTrip`) runs only where the data-protection Keychain works.
- **A lost or mismatched certificate is re-issued for the existing key** instead of failing: new fingerprint, so
  everything must pair again, but the store never gets stuck.
- **`KeychainIdentityStore.isDataProtectionKeychainAvailable` (addition).** This is the `hasKeychainEntitlement`
  of §7.1. A lookup does not show the missing entitlement (it answers "not found" either way **[V]**), only a
  write returns `-34018`, so the probe adds and removes an empty marker item
  (`com.malcomjones.remotedesktop.probe`).
- If `dataProtectionKeychain: true` is passed without the entitlement, `loadOrCreate` throws
  `.keychain(status: -34018, …)`; it does **not** fall back to the login keychain by itself (that would silently
  move the Mac's identity). The app decides with the probe.
- `KeyAccessibility` is the enum the design used without defining: `.whenUnlockedThisDeviceOnly`,
  `.afterFirstUnlockThisDeviceOnly`.
- `IdentitySelfTest.run(_ identity: DeviceIdentity, timeout:)` takes the `DeviceIdentity` (it reports the
  protection) and returns `Report { protection, fingerprint, passed, handshakeMilliseconds, failure, summary }`.

### Step 5 — Tailscale addresses, listener supervisor

- As designed, plus `ListenerSupervisor.state` (the current value) and `ListenerSupervisor.refusedHandshakes`
  (all listeners' refusals merged), which §5.2 did not list.
- `.listening(addresses:port:)` reports the port actually bound (it matters only when asking for port 0). If one
  address binds and another does not (the IPv6 one, say), the state is `.listening` with the ones that did.
  `.failed` means none could bind; it is retried on every poll and `refresh()`.
- A listener that ends by itself is dropped and rebound in the same pass.
- `stop()` stops accepting only. Closing the sessions already handed out is the caller's job (§5.2's
  "sessions closed" row is `AgentController`'s).
- `TailscaleAddress.isTailscale` refuses anything that is not a plain literal, including a scoped address
  (`fd7a:…%utun4`).
- **Not done here:** choosing between several `utun` interfaces that carry a CGNAT address by asking
  `tailscale status` (§5.1). The supervisor listens on what its `addresses` closure returns; the app can filter
  with `TailscaleCLI().status()?.addresses` (step 11) inside that closure's source.
- Real QUIC bound through the supervisor to `127.0.0.1` **[V]**; a real Tailscale address is go/no-go B.

### Step 7 — pairing code

- As designed. Details §3.1 left open: `PairingPayloadError.invalid(PairingPayload.Field)` with
  `Field = address | hostName | port | token | fingerprint | agentName | length`; a known key that appears twice
  is invalid; values are percent-decoded strictly (only unreserved characters may appear unescaped); base64url
  must be canonical (no padding, no stray bits).
- `init(parsing:)` enforces the rules of the table (address in 100.64.0.0/10, and so on). The memberwise
  initializer does not, so tests and the loopback self-tests can build a code for `127.0.0.1`.
- `text` cuts the agent name to 64 characters, and further if percent-encoding would push the code past 512
  bytes, so what the Mac shows always parses.
- `PairingToken` prints as `PairingToken(redacted)` wherever it is interpolated or described.

### Step 8 — paired records and stores

- `PairedHost.endpoints` is an extension in **`RDTransport`** (`Endpoint` lives there and `RDSecurity` cannot
  import it). Callers that import both see no difference.
- `KeychainPairedDeviceStore` in the login keychain **[V]** (`RD_KEYCHAIN_TESTS=1`); in the data-protection
  Keychain **[A]**, like the identity. `load()` returns oldest pairing first and leaves out an item that does not
  decode or whose account is not its own fingerprint (that device is then simply not paired).
- `FilePairedHostStore`: `{"version": 1, "hosts": […]}`, written atomically with
  `.completeFileProtectionUntilFirstUserAuthentication` and `isExcludedFromBackup` **[V on macOS]**. A corrupt
  file throws (`PairedStoreError.corrupt`) and is never overwritten by `save`; a missing file is an empty list.
- Store errors are `PairedStoreError` (`keychain(status:operation:)`, `file`, `corrupt`).

### Step 9 — pairing authority

- Every rule of §3.3 that belongs to the authority is a unit test with a hand-moved clock. The two rules that
  need a connection live elsewhere: the 1 s delay after a wrong token and the 5 s request deadline are
  `PairingResponder`'s (step 10); "at most 2 unpaired connections" is `AgentAdmission`'s (step 12).
- Additions to the §3.3 signature:
  - `offers: AsyncStream<PairingOffer?>` — the window opening and closing, for the pairing window's UI. A window
    that only runs out of time is noticed (and published) when something next asks (`pairingOffer`, `classify`,
    the verifier), so the UI runs its own countdown from `PairingOffer.expires`.
  - `rename(_:to:)` (the design's `changes` already spoke of renames).
  - `PairingFailure.storeFailed`: the token was right but the store threw. The window stays open. On the wire
    this is `denied`.
  - `changes` also fires on `noteConnected` (the menu shows "last connected"), and both streams start with the
    current value.
- `.full` does not close the window or use up the code; a fingerprint already on the list can pair again when
  the list is full (it replaces its own record).
- `.expired` is only ever seen by a request that was already connected when the time ran out; after that an
  unknown certificate fails TLS, and a late `redeem` says `.notPairing`.
- A revoke whose store call throws leaves the device paired (and throws), so the menu cannot show a revoke that
  did not happen.
- `TailscalePeer`, `TailscaleSelf`, `WhoisResult` and the `TailscaleWhois` protocol landed here (the authority's
  `redeem` takes a `TailscalePeer`); the JSON parser and the CLI are step 11.

### Step 10 — pairing on the wire

- `StreamKind.pairing = 0x06`, `PairingMessage` / `PairRequest` / `PairResult` / `PairingCodec` as designed
  (`PairingCodec.maxPayloadSize = 1024`; a `PairResult.Failure` string this build does not know decodes as
  `denied`). Protocol version stays 1.
- `PairingResponder` gained `wrongTokenDelay:` (1 s) and `closeGrace:` (2 s) parameters. After answering it waits
  up to `closeGrace` for the device to finish its half of the stream before closing, because over QUIC a close
  can overtake the answer. One request per connection; other streams on the connection are never read.
- `PairingFailure.noRequest` (addition): nothing usable arrived (no request within 5 s, a malformed or oversized
  message, the device hung up). Nothing is sent back in that case. On the wire `storeFailed` is `denied`.
- **What a client sees when no window is open [V, QUIC loopback]:** `connect` succeeds, the agent's TLS check then
  fails and the connection closes without an answer. `PairingClient` reports that as `.refused(.notPairing)`,
  which is also what a used or expired code looks like. A refusal by admission (whois, source address) looks
  the same from the phone.
- `PairingClient.pair` also compares `connection.peerFingerprint` with the code's fingerprint before it sends
  the token (the transport has pinned it already; this holds for transports that cannot). It tries the code's
  address, then its MagicDNS name. The returned host's `addresses` are: the address that worked, then the
  agent's `addresses`, then the host name; its `id` is the agent's ID, or the fingerprint hex if the agent sent
  none.
- Pair, then a normal session on the same QUIC listener with the window closed: **[V]**.

### Step 11 — Tailscale whois

- `TailscaleJSON` reads only `Node.StableID`, `Node.ComputedName` (else `Node.Name`), `Node.User`, `Node.Tags`,
  and `Self.UserID`, `Self.TailscaleIPs`, `Self.DNSName`, `BackendState`. Key names checked against Tailscale
  1.104.5 on this Mac **[V]**; fixtures are made-up data. `Tags` is absent for an untagged node **[V]**.
- `TailscaleCLI` **[V with `RD_TAILSCALE_TESTS=1` against the installed Tailscale]**: this Mac's own address
  returns its own user, an unused address returns `.notFound` ("peer not found" on stderr, exit 1). Everything
  else in `swift test` runs against a stand-in shell script: timeout, a failing tool, unparsable output, a
  missing tool.
- Only an IP literal is ever passed to the tool. `.peer` and `.notFound` are cached for 60 s per address and
  `status()` for 60 s; `.unavailable` is never cached. The initializer also takes `timeout:` (2 s) and
  `cacheLifetime:`. `TailscaleCLI.executable` is `nil` when no tool was found (the menu's warning line can say so).
- A consequence of the cache: after the owner removes a device from the tailnet, a paired device is still
  admitted on whois grounds for up to 60 s (it also still needs its paired certificate and a route).

### Step 12 — admission, connection log

- `AgentAdmission.admit` checks in the order of §4.3; every row is a test, including §5.3's table (whois answer ×
  mode). It classifies **twice**: once before asking Tailscale (so a stranger never causes a process to start)
  and once after (so a revoke during the wait wins).
- A tagged node is refused as `whoisDifferentUser`. A missing `status()` (no own user to compare with), a missing
  whois provider and a `nil` remote address all count as "cannot ask".
- Additions:
  - `WhoisMode` (`off | enforceWhenAvailable | required`) is `Codable`, for `UserDefaults`.
  - `AgentAdmission.setPolicy(_:)` (the Q2 switch changes the mode at run time) and `policy`.
  - `AgentAdmission.identityCheckUnavailable`: true after an admission that could not ask; the menu's warning line.
  - **Pairing slots.** "At most 2 unpaired connections" needs to know when one ends, so a `.pairing` admission
    takes a slot and `pairingEnded()` frees it. `AgentAdmission.pair(_:agent:node:)` runs the `PairingResponder`
    and frees the slot; the app should use that.
  - `AdmissionPolicy.loopback` (`requireTailscaleSource: false, allowLocalPeers: true, whois: .off`) for step 19's
    self-tests and loopback viewer.
- `ConnectionLog.recent` is `[ConnectionLog.Entry]` (`date`, `event`; `Codable`) instead of a tuple array, and
  `ConnectionLog.entries(in:)` reads a file back. One line per event: `{"date":"<ISO 8601>","event":{…}}`.
  File mode 0600 from creation, one rotation to `connections.log.1` **[V]**.
- "Refused handshakes at most once a minute" is `ConnectionLog.noteRefusedHandshake(address:)`: the first is
  written at once, the rest of that minute become one `refusedHandshakes(count:lastAddress:)` line. Feed it from
  `ListenerSupervisor.refusedHandshakes`.
- `ConnectionEvent` strings (`device`, `reason`, `node`) are free text chosen by the app. The type keeps tokens
  and content out only as long as the app passes names and reasons there, never a pairing code.

### Step 13 — client endpoints, the "not paired" endings, revoke

- `ClientSession(transport:endpoints:configuration:now:)` tries the endpoints in order and keeps the first that
  connects; `connectedEndpoint` says which. The one-endpoint initialiser of M2 remains and delegates to it.
  - `peerNotTrusted` on one endpoint → the next one is still tried (a stale address may now belong to another
    machine); if none connects the session ends `.agentIdentityMismatch`.
  - `rejectedByPeer` → `.notPaired` at once, no further endpoint.
- **Deviation — how the client learns that it is not paired.** In TLS 1.3 the client's handshake is complete before
  the agent has judged the client certificate, and the refusal then arrives as a plain connection loss
  (`POSIX 57`, the same as any close) **[V]**. `rejectedByPeer` is therefore never produced by `QUICTransport`
  today. Instead: a connection that is closed before the agent has answered anything, within
  `ClientSession.Configuration.refusalWindow` (2 s) of connecting, ends `.notPaired`.
  - Caveat: every silent close in that window reads as `.notPaired`, including an admission refusal of a paired
    device (not on the tailnet, whois) and an agent that quits in that instant. The app's text for `.notPaired`
    should say "this Mac did not accept this device" and offer pairing again, not claim a revoke.
- An agent that revokes a live session says `bye("revoked")` (`Bye.revoked`) and closes with `.unauthorized`:
  `AgentSession.stop(reason:code:)`. The client ends `.notPaired`. Any other goodbye is `.peerSaidBye` as before.
- **Fix in M2 code found by this step's tests.** `AgentSession.stop` marked the session as over before the goodbye
  was sent; the control loop could then close the connection first and the client saw `.connectionLost` instead of
  the goodbye (about 1.5 % of in-memory runs). The goodbye is now sent first **[V]** (1200 runs without a loss).
- Tests: endpoint order and fallback, identity mismatch, both "not paired" paths in memory, and over real QUIC
  with pinned certificates on loopback (paired session runs; unpaired certificate ends `.notPaired`; wrong agent
  certificate ends `.agentIdentityMismatch`).

### Apps and device acceptance (steps 4, 6, 14–21)

- **Go/no-go A passed [V, device]:** Mac (signed, with the Q1 entitlement) `secureEnclave`, mutual TLS 17.0 ms;
  iPhone Duo `secureEnclave`, 17.6 ms. Adding the entitlement needed this Mac registered to the team (done with
  `-allowProvisioningDeviceRegistration`, owner's OK); Screen Recording and Accessibility grants survived.
- **Go/no-go B passed [V, device]:** `lsof` shows only `UDP 100.94.237.0:7300`; the fd7a IPv6 listener did not bind
  and the supervisor stays `.listening` on IPv4. The phone reached it through the tunnel. Tailscale off/on was not
  tried on the device.
- **Acceptance (§8.2) [V, device], 2026-12-03:** the Duo paired by scanning and streamed; a never-paired client
  (ephemeral identity, any-agent trust) got `.notPaired` at once on 100.94.237.0 and timed out on the LAN address
  and 127.0.0.1; revoking the connected Duo dropped it ("This Mac revoked this device") and its reconnect was
  refused at the handshake. `connections.log` (mode 0600) held only the expected events.
- **Workspace `Package.resolved`:** Xcode did not write one for the workspace (it uses the package's), so only the
  package's file is committed (Q6).
- **App review fixes** (from a review of the app wiring): a connection still in admission can't start a session
  after Listening off / Disconnect All (a listen generation); `start`/`stop` can't overlap into an orphaned
  supervisor; a revoke between admission and session start is caught by re-classifying the device; first pairing
  waits for the bind; a late window close can't cancel a newer offer.
- **Menu jumping:** the 1 Hz stats line rebuilt the open menu (all observed changes do), so items moved under the
  pointer while a phone was connected. `AgentModel.stats` is now unobserved and read when the menu opens.
- **Device name:** iOS returns "iPhone" for `UIDevice.name` without the user-assigned-name entitlement, so that is
  what the Mac lists. Renaming (`PairingAuthority.rename`) is in the package but not in the menu yet.
- **Not done:** the optional connect notification (§7.1); choosing among several utun interfaces with
  `tailscale status`; the M2 `InputSessionTests` timeout flake seen once.

