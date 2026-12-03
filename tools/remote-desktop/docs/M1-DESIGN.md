# M1 design: Pixels on the phone

Status: proposed. Scope: milestone M1 of [PLAN.md](PLAN.md).

**Done when:** the Mac agent captures the main display, encodes H.264, and sends it over QUIC; the iPhone shows it
over Tailscale. Hardcoded host, no auth.

**Not in M1:** input (M2), pairing and pinning (M3), HEVC, adaptive bitrate, local cursor and fast reconnect (M4),
multi-monitor (M6), audio (M8). Each has a named slot below so it lands without rework.

Markers used in this doc: **[V]** = verified against the Xcode 27.2 SDKs or by running code on this Mac (§9),
**[A]** = assumed, to be confirmed by the step that first uses it.

## 1. Decisions at a glance

| Topic | Decision |
|---|---|
| Network API | The structured-concurrency API `NetworkListener<QUIC>` / `NetworkConnection<QUIC>` (macOS 26 / iOS 26) **[V]**, not `NWConnectionGroup` + `NWMultiplexGroup`. |
| Streams | One client-opened bidirectional **control** stream. Video is **one agent-opened unidirectional stream per frame**. Datagrams are enabled and exposed by the transport, but unused until audio (M8). |
| Stream typing | Every stream starts with a 1-byte `StreamKind`. |
| Message framing | Keep `Frame` (kind byte + u32 length) on reliable message streams. Unknown kinds become skippable instead of fatal. |
| Payload encoding | **Control plane: Codable JSON. Per-frame and per-event data: hand-rolled fixed binary.** |
| Versioning | ALPN `rdkit/1` selects the protocol family. `Hello` carries `minVersion`/`maxVersion`; the agent picks. Capabilities are open string sets. |
| Video wire format | AVCC (4-byte length-prefixed NAL units), exactly as VideoToolbox emits and CoreMedia consumes. Parameter sets travel in-band with **every keyframe**, in an explicit codec-neutral section. |
| TLS in M1 | Agent presents a self-signed dev identity. Client verifier accepts anything, through a `PeerVerifier` protocol that M3 replaces with a pinned one. |
| Backpressure | Frames are dropped **before encode**, never after, by a `FrameGate` that caps frames in flight at 3. |
| Package modules | Existing four plus one new: **`RDSession`** (agent and client session logic, platform-neutral, tested over an in-memory transport). |
| Where VideoToolbox lives | In the package (`RDMedia`), because it builds and tests on macOS with `swift test`. Only ScreenCaptureKit and the views stay in the apps. |
| Host config on iOS | Text field + port, stored in `UserDefaults` (`@AppStorage`). |

## 2. Wire protocol (`RDProtocol`)

### 2.1 Layers

```
QUIC connection (ALPN "rdkit/1", TLS 1.3)
├── bidi stream, opened by client:  [StreamKind.control] Frame Frame Frame …      (JSON control messages)
├── uni stream, opened by agent:    [StreamKind.video] VideoFrameHeader ParamSets? AVCC-payload FIN   (one per frame)
├── (M2) bidi stream by client:     [StreamKind.input] Frame(kind: .input) …      (binary)
└── datagrams (M8 audio)
```

`StreamKind` (first byte of every stream; raw values are on the wire):

| Value | Kind | Opened by | Milestone |
|---|---|---|---|
| `0x01` | control | client | M1 |
| `0x02` | video frame | agent | M1 |
| `0x03` | input | client | M2 |
| `0x04` | clipboard | either | M7 |
| `0x05` | file | either | M9 |

A receiver that sees an unknown `StreamKind` drains and ignores that stream. It does not close the connection.

### 2.2 Framing: keep `Frame`, make it tolerant

The existing `kind (u8) + length (u32 BE) + payload` envelope stays. It is small, already tested, and is also what
the TCP fallback (§7) would multiplex on. Two changes:

1. **Unknown kinds are skipped, not thrown.** `Frame` stores `rawKind: UInt8` and exposes `kind: MessageKind?`.
   `FrameDecoder` yields the frame and the reader ignores kinds it doesn't know. `FrameDecodingError.unknownKind`
   is removed. A newer peer can then add a kind without breaking an older one.
2. **Per-decoder size limit.** `FrameDecoder(maxPayloadSize:)`, default 64 KiB for control. The 16 MiB constant
   stays as the absolute ceiling for later file and clipboard streams.

`MessageKind` gains nothing in M1. Values `0x06` (video) and `0x07` (audio) are reserved for the TCP fallback.

### 2.3 Payload encoding

| Plane | Encoding | Why |
|---|---|---|
| Control (handshake, config, keyframe request, stats, ping) | `Codable` JSON, envelope `{"type":"hello","body":{…}}` | A handful of messages per second, so size is irrelevant. Adding an optional field or a new message type is backward compatible for free (unknown keys ignored, unknown `type` decodes to `.unknown` and is dropped). Readable in logs. |
| Video frame header, later input events and audio packets | Fixed big-endian binary via `ByteWriter` / `ByteReader` | Sent 60+ times a second; must be allocation-light and exact. Evolvable through an explicit `headerSize` byte: readers skip header bytes they don't understand. |

`JSONEncoder` uses `.sortedKeys` so tests can compare bytes. All new fields added after M1 must be optional.

### 2.4 Control messages for M1

```swift
public enum ControlMessage: Sendable, Equatable {
    case hello(Hello)                   // client → agent, first message
    case helloAck(HelloAck)             // agent → client
    case reject(Reject)                 // agent → client, then close
    case startVideo(StartVideo)         // client → agent
    case videoConfig(VideoConfig)       // agent → client, before the first frame and on every reconfigure
    case requestKeyframe(RequestKeyframe) // client → agent
    case stats(ClientStats)             // client → agent, 1 Hz
    case ping(Ping), pong(Pong)         // either way; RTT and clock offset
    case bye(Bye)                       // either way
    case unknown(type: String)          // decoded but ignored
}
```

| Message | Fields |
|---|---|
| `Hello` | `minVersion`, `maxVersion` (UInt16), `deviceName`, `deviceModel`, `appVersion`, `capabilities` |
| `Capabilities` | `videoCodecs: [String]` (M1: `["h264"]`), `maxVideoWidth`, `maxVideoHeight`, `maxFps`, `features: [String]` (open set; M1: `["datagrams"]`) |
| `HelloAck` | `version`, `agentName`, `capabilities`, `sessionID` |
| `Reject` | `code` (`versionMismatch`, `busy`, `unauthorized`, `protocolError`), `message` |
| `StartVideo` | `displayID: UInt32?` (nil = main display), `codec`, `maxWidth`, `maxHeight`, `fps` |
| `VideoConfig` | `streamID: UInt8`, `epoch: UInt8`, `codec`, `width`, `height`, `fps`, `bitrate`, `displayID` |
| `RequestKeyframe` | `streamID`, `reason` (`start`, `gap`, `decodeError`, `foreground`) |
| `ClientStats` | `framesReceived`, `framesDisplayed`, `framesDropped`, `keyframeRequests`, `bytesReceived`, `lastFrameID`, `latencyMs`, `rttMs` |
| `Ping` / `Pong` | `id`, `sentAt` (sender clock, µs); pong adds `receivedAt` (responder clock, µs) |
| `Bye` | `reason` |

Version rule: `chosen = min(client.maxVersion, agent.maxVersion)`; reject with `versionMismatch` if
`chosen < max(client.minVersion, agent.minVersion)`. `protocolVersion` stays `1`; add
`minSupportedProtocolVersion = 1`.

### 2.5 Handshake state machines

Two pure value types with no I/O and no clock, so they unit-test exhaustively. The session actor feeds them
messages and performs the actions they return.

```swift
public struct ClientHandshake: Sendable {
    public enum State: Equatable { case idle, awaitingAck, awaitingConfig, streaming(VideoConfig), failed(Reject.Code) }
    public enum Action: Equatable { case send(ControlMessage), established(HelloAck), configured(VideoConfig), fail(Reject.Code) }
    public mutating func start(hello: Hello, request: StartVideo) -> [Action]
    public mutating func receive(_ message: ControlMessage) -> [Action]
}
public struct AgentHandshake: Sendable { /* mirror: awaitingHello → awaitingStart → streaming */ }
```

Sequence:

```
client                                agent
  │── open bidi stream, [0x01] ────────▶│
  │── hello ───────────────────────────▶│  check version, single-viewer rule
  │◀─────────────── helloAck / reject ──│
  │── startVideo ──────────────────────▶│  start capture + encoder
  │◀────────────────────── videoConfig ─│
  │◀═══ uni stream per frame (IDR first)│
  │── ping / stats / requestKeyframe ──▶│
```

The session applies a 5 s timeout to each waiting state. A second viewer gets `reject(busy)` in M1.

Later milestones slot in as: M3 adds an optional `pairingToken` to `Hello` (identity itself is at the TLS layer);
M4 adds `"hevc"` to `videoCodecs` and uses `stats` for bitrate; M6 adds a `displayList` message and uses
`displayID` plus a new `streamID`/`epoch`; M8 adds `audioConfig` and uses datagrams.

## 3. Transport (`RDTransport`)

### 3.1 Why the new Network API

`NetworkListener<QUIC>` and `NetworkConnection<QUIC>` are async/await-native and `Sendable`, so there are no
dispatch queues, no callback-to-`AsyncStream` bridges for state, and no `NWConnectionGroup.extract` dance to open a
stream. Both deployment targets (iOS 27, macOS 26) have it. A throwaway loopback program confirmed everything M1
needs **[V]** (§9). `NWConnectionGroup` stays the escape hatch if a blocking bug shows up; only `QUICTransport.swift`
would change.

### 3.2 The `Transport` protocols

The M0 `Transport` (connect / send frame / frames) is replaced. It becomes a factory, and the connection exposes
streams and datagrams. Bytes cross this boundary as `Data` (what Network.framework and `CMBlockBuffer` both speak);
`Frame` keeps `[UInt8]` because it only carries small control payloads.

```swift
public protocol Transport: Sendable {
    func connect(to endpoint: Endpoint) async throws -> any TransportConnection
    func listen(on binding: ListenerBinding) async throws -> any TransportListener
}

public protocol TransportListener: Sendable {
    var port: UInt16 { get }
    var connections: AsyncThrowingStream<any TransportConnection, any Error> { get }   // single consumer
    func stop() async
}

public protocol TransportConnection: Sendable {
    func openStream(_ direction: StreamDirection) async throws -> any TransportStream  // .bidirectional | .unidirectional
    var inboundStreams: AsyncThrowingStream<any TransportStream, any Error> { get }    // single consumer
    func sendDatagram(_ data: Data) async throws
    var inboundDatagrams: AsyncStream<Data> { get }
    var maxDatagramPayload: Int { get }
    var peerFingerprint: CertificateFingerprint? { get }                               // logged in M1, enforced in M3
    func close(_ code: CloseCode) async
}

public protocol TransportStream: Sendable {
    var id: UInt64 { get }
    var isUnidirectional: Bool { get }
    func send(_ data: Data, endOfStream: Bool) async throws
    func receive(atMost: Int) async throws -> (data: Data, endOfStream: Bool)
}

public enum ListenerBinding: Sendable { case any(port: UInt16), loopback(port: UInt16), address(String, port: UInt16) }
public enum CloseCode: UInt64, Sendable { case normal = 0, protocolError = 1, versionMismatch = 2, busy = 3, unauthorized = 4, internalError = 5 }
```

Helpers on top (extensions, so mocks get them free): `TransportStream.readToEnd(limit:)`, and
`FramedStream` which wraps a stream and offers `send(_ frame:)` and `frames: AsyncThrowingStream<Frame, Error>`.

Implementations:

| Type | Purpose |
|---|---|
| `QUICTransport(tls: TLSConfiguration, options: QUICOptions)` | Production. |
| `InMemoryTransport.makePair()` | Two connected `TransportConnection`s built on `AsyncStream`s inside an actor. Supports injected datagram loss and per-stream delay, so reorder and gap handling can be tested deterministically. |
| later: `TailscaleKitTransport`, `TCPUDPTransport` | Same protocols; apps untouched. |

### 3.3 QUIC configuration

| Setting | Value | Note |
|---|---|---|
| ALPN | `["rdkit/1"]` | Bump only for a change `Hello` negotiation can't express. |
| `maxUDPPayloadSize` | `1232` | Tailscale MTU 1280 − 40 (IPv6) − 8 (UDP). Avoids relying on PMTU discovery inside the tunnel. |
| `maxDatagramFrameSize` | `1200` on both ends | Turns datagrams on from day one. |
| `maxDatagramPayload` (ours) | constant `1150` | Our own limit. `usableDatagramFrameSize` read `0` in the spike and oversized sends did not throw **[V]**, so we never trust the stack to tell us. |
| `idleTimeout` | `30_000` ms | Tightened with reconnect in M4. |
| `keepalive` | on, about 5 s **[A]** (property exists **[V]**, values not yet exercised) | A static screen sends no video. |
| `initialMaxUnidirectionalStreams` | client `64` | Stream credit is replenished automatically as frame streams finish **[V]** (3,000 streams sent with a limit of 8). |
| `initialMaxBidirectionalStreams` | `8` both ends | Control, input, clipboard, files. |
| `initialMaxData` / `initialMaxStreamDataUnidirectional` | client `8 MiB` / `2 MiB` | A large keyframe must not stall on flow control. |
| Service class | `.interactiveVideo` **[A]** | Via `NWParametersBuilder.serviceClass`. |

Stream-per-frame vs datagrams for video, decided for M1: **stream per frame.** QUIC does fragmentation,
retransmission, congestion control and MTU handling for us; a lost packet delays only its own frame; and it was
measured working (3,000 × 20 KB frames in 0.76 s over loopback, delivered in order). Datagram video needs our own
fragmentation, loss recovery and pacing, which is M4-sized work with no M1 payoff. If M4 measurements on cellular
show retransmission latency hurts, video can move to datagrams behind the same `VideoFrameHeader`.

### 3.4 TLS in M1, and exactly where M3 plugs in

```swift
// RDSecurity
public struct TLSIdentity: @unchecked Sendable {            // wraps sec_identity_t
    public static func importPKCS12(_ data: Data, passphrase: String) throws -> TLSIdentity   // in-memory only
    public var certificateFingerprint: CertificateFingerprint { get }
}
public protocol PeerVerifier: Sendable {
    func verify(certificateChain: [Data]) async -> Bool     // DER, leaf first
}
public struct InsecureAcceptAnyPeer: PeerVerifier { }        // M1 only; the name is meant to look wrong
public struct TLSConfiguration: Sendable {
    public var identity: TLSIdentity?                        // agent: required. client: nil in M1, set in M3
    public var verifier: any PeerVerifier
    public var requireClientCertificate: Bool                // false in M1
}
```

`QUICTransport` maps this onto Network.framework in one place:

| `TLSConfiguration` | Network.framework call **[V]** |
|---|---|
| `identity` | `QUIC(alpn:).tls.localIdentity(sec_identity_t)` |
| `verifier` | `.tls.certificateValidator { metadata, trust in … }` (async, `@Sendable`). The transport turns `sec_trust_t` into DER via `sec_trust_copy_ref` → `SecTrustCopyCertificateChain` → `SecCertificateCopyData` and calls `verifier.verify`. |
| `requireClientCertificate` | `.tls.peerAuthentication(.required)` on the listener |

**M3 changes only these things:** swap `InsecureAcceptAnyPeer` for `PinnedPeerVerifier(fingerprints:)`, give the
client an identity, set `requireClientCertificate = true`, and switch `ListenerBinding.any` to `.address(tailscaleIP)`.
No protocol, session or app-structure change.

**Agent identity in M1.** Apple has no public API to mint a certificate, and M1 should not take a dependency for
it. `DevIdentityStore` in the Mac app runs `/usr/bin/openssl` once to create an RSA-2048 self-signed PKCS#12 in
`~/Library/Application Support/RemoteDesktopAgent/` (directory mode 0700), then loads it with
`SecPKCS12Import` + `kSecImportToMemoryOnly`, so nothing touches the keychain **[V]**. Use RSA here: a P-256 key
exported by the system LibreSSL crashes `SecPKCS12Import` with an uncatchable exception **[V]**. M3 replaces this
with a keychain-backed identity generated in-process (see open questions).

**Listener binding.** M1 uses `.any(port: 7300)`. The hook is `ListenerBinding`, applied with
`NWParametersBuilder.localEndpoint(_:)` / `.localPort(_:)` **[V: modifiers exist; A: behaviour on a `utun` address]**.

### 3.5 Concurrency model

- No dispatch queues in the transport. `QUICConnection` and `QUICStream` are `final class … : Sendable` wrappers
  with immutable stored properties around Network's own `Sendable` types.
- Inbound streams: one long-lived task calls `connection.inboundStreams { stream in continuation.yield(stream) }`.
  A stream stays usable after that handler returns **[V]**, which is what makes the `AsyncThrowingStream` shape possible.
- `NetworkConnection` has no `cancel()` **[V]**. `close(_:)` sets `applicationError`, cancels the wrapper's tasks
  and drops the reference. The listener stops when the task running `listener.run` is cancelled **[A]**; the
  loopback test asserts the peer sees the close.
- Session logic lives in actors (`AgentSession`, `ClientSession`). Everything crossing an actor boundary is a
  `Sendable` value type (`Frame`, `ControlMessage`, `EncodedFrame`, `Data`). `CMSampleBuffer` and `CVPixelBuffer`
  never cross one (§4.3).

## 4. Video pipeline

```
Mac:  SCStream ─▶ FrameGate ─▶ H264Encoder (VT) ─▶ EncodedFrame ─▶ AgentSession ─▶ uni stream per frame
iOS:  uni streams ─▶ VideoFrameHeader parse ─▶ FrameReorderBuffer ─▶ CMSampleBuffer ─▶ AVSampleBufferDisplayLayer
```

### 4.1 Capture (Mac app, ScreenCaptureKit)

| `SCStreamConfiguration` | Value |
|---|---|
| Content | `SCContentFilter(display: main, excludingWindows: [])`, where main is the `SCDisplay` whose `displayID == CGMainDisplayID()` |
| `width` × `height` | Display pixel size, aspect-fitted into the client's `maxWidth × maxHeight`, capped at 3840 × 2160, rounded down to even |
| `pixelFormat` | `kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange` (`420v`): the encoder's native input, so no colour conversion |
| `colorMatrix` / `colorSpaceName` | `ITU_R_709_2` / sRGB |
| `minimumFrameInterval` | `1 / fps`, where `fps = min(client fps, 60)` |
| `queueDepth` | `4` (the pipeline retains one buffer for keyframe re-encode, see below) |
| `showsCursor` | `true` (the separate cursor channel is M4) |
| `scalesToFit` | `true` |
| `capturesAudio` | `false` |

- **Idle skipping:** read `SCStreamFrameInfo.status` from the sample attachments and process only `.complete` and
  `.started`. Everything else is dropped before the gate.
- **Keyframe while the screen is static:** the pipeline keeps the last `CVPixelBuffer`. A keyframe request with no
  new capture re-encodes that buffer with `ForceKeyFrame`. Without this a client that joins or recovers on a
  static screen sees nothing.
- **Lifetime:** capture starts on `startVideo` and stops when the session ends, so the recording indicator is
  only on while someone is connected.
- **Timestamp:** the sample buffer's presentation time (host clock) in microseconds becomes `captureTimestamp`.

### 4.2 Encode (`RDMedia`, VideoToolbox)

Session creation: `kCMVideoCodecType_H264`, encoder specification
`[kVTVideoEncoderSpecification_EnableLowLatencyRateControl: true]` **[V]**. Per the header, low-latency mode
already enforces infinite GOP, no B-frames and High profile **[V]**.

| Property | Value |
|---|---|
| `RealTime` | `true` |
| `AllowFrameReordering` | `false` |
| `ProfileLevel` | `kVTProfileLevel_H264_High_AutoLevel` |
| `ExpectedFrameRate` | `fps` |
| `AverageBitRate` | `clamp(width × height × fps × 0.07, 2 Mbps, 20 Mbps)`; fixed for the session in M1 |
| `MaxKeyFrameInterval` | effectively infinite; IDR only on demand |
| `PrioritizeEncodingSpeedOverQuality` | `true` |
| `MaxFrameDelayCount` | `0` |
| Colour primaries / transfer / matrix | 709 |

IDR handling: the first frame of a session, and any frame after `requestKeyframe()`, is encoded with
`kVTEncodeFrameOptionKey_ForceKeyFrame`. Requests are coalesced (at most one forced IDR per 250 ms).

```swift
public final class H264Encoder {                       // not Sendable; owned by the capture pipeline
    public init(width: Int, height: Int, fps: Int, bitrate: Int) throws
    public func encode(_ pixelBuffer: CVPixelBuffer, timestamp: MediaTimestamp, forceKeyframe: Bool,
                       onOutput: @escaping @Sendable (EncodedFrame) -> Void) throws
    public func invalidate()
}
```

The output callback converts on VideoToolbox's thread: it copies the AVCC bytes out of the `CMBlockBuffer`, reads
keyframe-ness from the sample attachments (`NotSync` absent), and for keyframes pulls SPS and PPS out of the format
description with `CMVideoFormatDescriptionGetH264ParameterSetAtIndex`. The result is a `Sendable` value:

```swift
public struct EncodedFrame: Sendable, Equatable {
    public var streamID: UInt8, epoch: UInt8, frameID: UInt32
    public var captureTimestamp: MediaTimestamp
    public var isKeyframe: Bool
    public var parameterSets: [Data]        // empty unless keyframe. H.264: [SPS, PPS]; HEVC later: [VPS, SPS, PPS]
    public var payload: Data                // AVCC: 4-byte big-endian length + NAL, repeated
}
```

### 4.3 Backpressure and isolation on the Mac

- **`FrameGate`** (`RDMedia`, a `Sendable` class around a `Mutex<Int>`): the pipeline calls `tryEnter()` before
  encoding and the session calls `leave()` when that frame's stream send returns. Limit 3. If the gate is full the
  captured frame is skipped **before encode**. With an infinite GOP, dropping an already-encoded frame would break
  every frame after it; dropping before encode costs nothing but frame rate.
- `AgentSession` sends frames **sequentially** (`for await frame in frames`), one new uni stream each. A slow
  network makes `send` wait, the gate fills, and capture frames are skipped. That is the whole M1 congestion
  response; bitrate adaptation is M4.
- **Isolation:** `ScreenVideoSource` is an actor whose executor is the serial `DispatchSerialQueue` handed to
  `SCStream.addStreamOutput(_:type:sampleHandlerQueue:)`. The `SCStreamOutput` callback is already on that queue,
  so it enters with `assumeIsolated` and never hops. `CMSampleBuffer`, `CVPixelBuffer` and the encoder stay inside
  that actor; only `EncodedFrame` leaves, through an `AsyncStream`.

### 4.4 Video frame on the wire

After the `0x02` stream-kind byte, all integers big-endian:

| Offset | Size | Field | Notes |
|---|---|---|---|
| 0 | 1 | `headerSize` | `24` in v1. Readers skip any extra bytes, so fields can be appended. |
| 1 | 1 | `flags` | bit 0 keyframe, bit 1 has parameter sets, bit 2 discontinuity (first frame of an epoch) |
| 2 | 1 | `streamID` | One per video stream. M1 always `1`; M6 uses one per display. |
| 3 | 1 | `epoch` | Matches the `VideoConfig` this frame was encoded under. |
| 4 | 4 | `frameID` | Increments by 1 per sent frame within a stream. |
| 8 | 8 | `captureTimestamp` | Microseconds, agent host clock. |
| 16 | 2 | `parameterSetsLength` | Byte length of the section below; `0` if absent. |
| 18 | 2 | reserved | `0` |
| 20 | 4 | `payloadLength` | AVCC bytes. Redundant with the stream's FIN on QUIC, but required by the TCP fallback and datagram reassembly. |

Then, if present, the parameter-set section: `count (u8)`, then `length (u16) + bytes` per set. Then the AVCC
payload. Then FIN. A receiver rejects a frame stream over 8 MiB or one whose lengths disagree with the bytes read.

Why AVCC and not Annex B: VideoToolbox emits AVCC and `CMSampleBuffer` wants AVCC, so neither side converts.
Why parameter sets in every keyframe rather than in `VideoConfig`: a keyframe is then decodable on its own, which
is what recovery, reconnect and mid-stream reconfiguration all need.

### 4.5 Receive and display (iOS)

1. `ClientSession` runs one task per inbound video stream: `readToEnd(limit: 8 MiB)`, parse, hand the
   `EncodedFrame` to the reorder buffer.
2. **`FrameReorderBuffer`** (`RDMedia`, pure, injected clock). Streams complete independently, so frame N+1 can
   finish before N.
   - `frameID == expected`: deliver, then drain any held successors.
   - `frameID < expected`: drop (late).
   - `frameID > expected`: hold. If more than 4 are held, or the oldest has waited over 200 ms, declare a **gap**:
     emit `requestKeyframe(.gap)` (at most once per 500 ms) and discard non-keyframes until a keyframe arrives.
   - A keyframe with `frameID >= expected` always resynchronises immediately, discarding anything older.
3. **`SampleBufferFactory`** (`RDMedia`, CoreMedia): when a keyframe's parameter sets differ from the cached ones,
   build a new format description with `CMVideoFormatDescriptionCreateFromH264ParameterSets` (NAL length size 4).
   Wrap the payload in a `CMBlockBuffer`, create a ready `CMSampleBuffer` with the capture timestamp as PTS, and
   set `kCMSampleAttachmentKey_DisplayImmediately = true`, plus `NotSync` / `DependsOnOthers` on non-keyframes.
4. **`VideoDisplaySink`** (`RDMedia`, AVFoundation): enqueues on `AVSampleBufferDisplayLayer.sampleBufferRenderer`.
   If the renderer reports failure or `requiresFlushToResumeDecoding`, flush and send `requestKeyframe(.decodeError)`.
5. Returning to the foreground: flush, then `requestKeyframe(.foreground)`.

Note on the display API: in the iOS 27 SDK, `enqueueSampleBuffer:` and `flush` on the renderer are marked
deprecated in favour of `AVSampleBufferRenderSynchronizer.sampleBufferReceiver(adding:)` and
`Receiver.enqueueImmediately(_:)` **[V]**. M1 uses the classic calls (they still work and their
`DisplayImmediately` behaviour is well known) and keeps them inside `VideoDisplaySink` so the migration is one
file. Whether the new receiver path honours immediate display without a running timebase is unverified; see open
questions.

### 4.6 Latency measurement

`ping`/`pong` once a second gives RTT and a clock offset (`offset = pong.receivedAt − (ping.sentAt + rtt/2)`).
Latency per frame is `now − (captureTimestamp − offset)` at enqueue time. The client reports the smoothed value in
`stats` and shows it on screen. This is capture-to-enqueue, not true glass-to-glass, and is labelled as such.

### 4.7 What lives where

| Code | Location | Tested by |
|---|---|---|
| `VideoFrameHeader`, `EncodedFrame`, parameter-set section coding | `RDMedia` (pure) | `swift test` |
| `FrameReorderBuffer`, `FrameGate`, `DatagramPacketizer` | `RDMedia` (pure) | `swift test` |
| `SampleBufferFactory`, encoder-output → `EncodedFrame` | `RDMedia` (CoreMedia) | `swift test` on macOS |
| `H264Encoder` | `RDMedia` (VideoToolbox) | `swift test`, skipped when no hardware encoder |
| `VideoDisplaySink` | `RDMedia` (AVFoundation) | Exercised by the loopback viewer |
| `AgentSession`, `ClientSession`, `VideoSource` protocol | `RDSession` | `swift test` over `InMemoryTransport` and loopback QUIC |
| `ScreenCapturer`, `ScreenVideoSource` | Mac app | Manual + loopback viewer |
| `VideoDisplayView` (`UIViewRepresentable` / `NSViewRepresentable`) | Apps | Manual |

## 5. App structure

### 5.1 Shared session layer (`RDSession`)

```swift
public protocol VideoSource: Sendable {                 // implemented by the Mac app; faked in tests
    func start(_ request: StartVideo, gate: FrameGate) async throws -> (config: VideoConfig, frames: AsyncStream<EncodedFrame>)
    func requestKeyframe() async
    func stop() async
}

public actor AgentSession {                             // one per connected viewer
    public init(connection: any TransportConnection, source: any VideoSource, info: AgentInfo)
    public func run() async throws                      // returns when the session ends
    public nonisolated var events: AsyncStream<AgentSessionEvent> { get }   // connected, stats, ended
}

public actor ClientSession {
    public init(transport: any Transport, endpoint: Endpoint, hello: Hello, request: StartVideo)
    public func run() async throws
    public nonisolated var frames: AsyncStream<EncodedFrame> { get }        // in order, gap-free or keyframe-led
    public nonisolated var events: AsyncStream<ClientSessionEvent> { get }  // state, config, stats
    public func requestKeyframe(_ reason: RequestKeyframe.Reason) async
}
```

### 5.2 Mac agent

| Type | Isolation | Role |
|---|---|---|
| `AgentModel` | `@MainActor @Observable` | What the menu shows: listening port, permission state, connected device, fps, bitrate. |
| `AgentController` | `actor` | Owns the `QUICTransport` listener. For each connection creates an `AgentSession`; rejects a second viewer. Forwards events to `AgentModel`. |
| `DevIdentityStore` | plain `struct`, async | Creates or loads the dev PKCS#12 (§3.4). |
| `ScreenCapturer` | `NSObject`, `SCStreamOutput`, `SCStreamDelegate` | Thin delegate; forwards into `ScreenVideoSource` on the sample queue. |
| `ScreenVideoSource` | `actor` on the capture queue | Implements `VideoSource`: capture config, idle skip, gate, `H264Encoder`, last-buffer keyframe. |
| `ScreenRecordingPermission` | `@MainActor` | `CGPreflightScreenCaptureAccess` / `CGRequestScreenCaptureAccess`, plus a deep link to System Settings. |
| `LoopbackViewerWindow` | `#if DEBUG` | A window running `ClientSession` against `127.0.0.1` (§6.3). |

Menu in M1: status line, "Grant Screen Recording…" when needed, the agent's Tailscale-reachable host hint and port,
"Open Loopback Viewer" (debug), Quit.

### 5.3 iOS client

| Type | Isolation | Role |
|---|---|---|
| `HostsView` | view | M1: a form with host and port (`@AppStorage("rd.host")`, `@AppStorage("rd.port")`, default 7300) and a Connect button. |
| `SessionModel` | `@MainActor @Observable` | `state` (`idle`, `connecting`, `streaming(VideoConfig)`, `failed(String)`), stats, owns the `ClientSession` and its tasks. |
| `SessionView` | view | Full-screen `VideoDisplayView`, a small stats overlay, Disconnect. Pushed outside any `NavigationStack` content container, as PLAN §2.5 requires for the later `ArrangementView`. |
| `VideoDisplayView` | `UIViewRepresentable` | Hosts a `UIView` whose `layerClass` is `AVSampleBufferDisplayLayer`, `videoGravity = .resizeAspect`. Hands the layer to a `VideoDisplaySink`. |

Why a text field and not a build setting: the host changes between LAN IP, `100.x` address and MagicDNS name during
testing, and editing it on the device beats rebuilding. M3 replaces the form with the paired-hosts list.

Lifecycle in M1: on `scenePhase == .background` the session is closed; on `.active` it reconnects if it was
connected. Proper fast reconnect is M4.

Info.plist (via `INFOPLIST_KEY_*` build settings): add `NSLocalNetworkUsageDescription`. No ATS keys (§7).

## 6. Testing

### 6.1 Unit tests (`swift test`, no simulator)

| Target | Tests |
|---|---|
| `RDProtocolTests` | Existing frame tests, updated: unknown kind is yielded and skippable; per-decoder size limit. **Framing fuzz:** random frame sequences split at random byte boundaries round-trip; random garbage never crashes or over-allocates. `ControlMessage` round-trip for every case; unknown `type` → `.unknown`; unknown keys ignored; a golden-bytes test pinning the JSON shape. `ByteReader` bounds (truncated input throws, never traps). |
| `RDProtocolTests` (handshake) | Happy path both sides; version mismatch → `reject`; message in the wrong state → `protocolError`; duplicate `hello`; `videoConfig` with a new epoch while streaming; unknown messages ignored in every state. |
| `RDMediaTests` | `VideoFrameHeader` round-trip and golden bytes; `headerSize` larger than 24 is skipped correctly; truncated and inconsistent lengths rejected. Parameter-set section round-trip (0, 2, 3 sets). `FrameReorderBuffer`: in order, swapped pairs, late frame, gap by count, gap by timeout (fake clock), keyframe resync, request rate limit, `frameID` wrap-around. `FrameGate` limit and concurrent enter/leave. |
| `RDMediaTests` (packetizer) | `DatagramPacketizer` round-trip for sizes 0, 1, exactly one fragment, one byte over, and 1 MiB; **every datagram ≤ `maxDatagramPayload` (1150) and that constant + QUIC/UDP/IPv6 overhead ≤ 1280**; shuffled order reassembles; a missing fragment yields no frame and is evicted; duplicate fragments ignored. |
| `RDMediaTests` (CoreMedia) | Parameter sets → format description → dimensions match. `EncodedFrame` → `CMSampleBuffer` has the right attachments and PTS. |
| `RDMediaTests` (VideoToolbox) | Encode 30 synthetic `CVPixelBuffer`s, check the first is a keyframe with SPS + PPS, force a keyframe mid-run, then decode all of them with a `VTDecompressionSession` built from `SampleBufferFactory` output. `.enabled(if: hardware H.264 encoder present)` so CI VMs skip it. |
| `RDSecurityTests` | PKCS#12 fixture imports in memory; fingerprint equals a precomputed SHA-256; `InsecureAcceptAnyPeer` and a test pinned verifier. |
| `RDTransportTests` | `InMemoryTransport`: streams both directions, FIN, datagram loss injection, close propagation. |
| `RDSessionTests` | Over `InMemoryTransport` with a fake `VideoSource`: handshake completes; frames arrive in order; a delayed stream triggers `requestKeyframe` and the fake source receives it; gate limits frames in flight; `busy` for a second viewer; handshake timeout. |

### 6.2 Loopback QUIC in `swift test` (feasible **[V]**)

`RDTransportTests/QUICLoopbackTests`: listen on `.loopback(port: 0)` with the fixture identity, connect to
`127.0.0.1`, then assert: bidi echo; 500 agent-opened uni streams of 20 KB all arrive intact with a client stream
limit of 8; a 1,000-byte datagram echoes; the verifier is called and a rejecting verifier fails the connection;
close is observed by the peer. `RDSessionTests` repeats the fake-source session test over real QUIC.

The fixture is an RSA-2048 PKCS#12 committed under `Tests/RDTransportTests/Fixtures/` (test-only key, 10-year
validity), declared with `resources: [.copy("Fixtures")]`.

### 6.3 macOS loopback check (manual, no phone)

MacAgent debug menu → **Open Loopback Viewer**: a window running the real `ClientSession` + `VideoDisplaySink`
against `127.0.0.1:7300`. It exercises capture, encode, QUIC, reorder, decode and display on one machine and shows
fps, bitrate and latency (clock offset is zero, so the number is exact). Acceptance for M1: 60 fps while dragging a
window, under 50 ms capture-to-enqueue, recovery within one second after the viewer is closed and reopened, and a
correct picture when opened on a completely static screen.

## 7. Risks for M1

| Risk | Mitigation | Fallback trigger |
|---|---|---|
| **QUIC through the Tailscale VPN on iOS** (UDP inside WireGuard, MTU 1280, cellular NAT) | `maxUDPPayloadSize = 1232`. Step 9 below is a go/no-go gate run **before** any video work: handshake + ping over the tailnet on Wi-Fi and on cellular. | QUIC cannot complete a handshake over the tailnet on cellular, or drops within 60 s of idle with keepalive on, after one day of debugging. Then build `TCPUDPTransport` (TCP for streams using `Frame` kinds, UDP + `DatagramPacketizer` for video) behind the same protocols. |
| New Network API is young | The spike covered every call M1 uses. All of it is confined to `QUICTransport.swift`. | A blocking bug → reimplement that one file on `NWConnectionGroup` / `NWMultiplexGroup`. |
| **Screen Recording permission** on a debug build | Both apps are signed with the team's development certificate (automatic signing), so the TCC grant is tied to a stable identity and survives rebuilds. Ad-hoc signing would re-prompt on every build; don't use it. The agent must be relaunched after the first grant; the menu says so. macOS periodically re-asks apps that capture without the system picker **[A]**; accepted for M1. | none |
| Capture can't be tested in `swift test` (no TCC for the test runner) | That is why only the thin `ScreenCapturer` is in the app and the encoder is tested with synthetic buffers. | none |
| **Local network permission on iOS** | Traffic to a `100.x` address goes through the VPN interface and should not prompt **[A]**, but testing against the Mac's LAN IP will. `NSLocalNetworkUsageDescription` is set so the prompt is well-formed; a denied prompt surfaces as a `waiting` state, which `SessionModel` shows as "Check Local Network permission". | none |
| **ATS** | ATS governs URL Loading System HTTP(S), not raw Network.framework QUIC, so no exception keys are needed **[A]**. Trust is decided solely by our `certificateValidator`. | none |
| macOS application firewall | If enabled, the signed agent triggers one "accept incoming connections" prompt. Documented in the README. | none |
| H.264 at Retina sizes | Output is capped at 3840 × 2160 and normally far smaller because it is fitted to the phone's request. | Encoder creation fails → retry at half size and log. |
| No auth in M1 | The agent listens on all interfaces without authentication. It only listens while the menu shows "Listening", which is **off by default at launch in M1** and must be switched on. Don't leave it running on untrusted networks until M3. | none |
| Static screen shows nothing | Last-buffer keyframe re-encode (§4.1) and QUIC keepalive. Covered by the loopback acceptance check. | none |

## 8. Implementation steps

Paths are relative to `tools/remote-desktop/`. `Kit/` abbreviates `Packages/RemoteDesktopKit/`. Each step should
leave `swift test` green.

| # | Tag | Step | Files |
|---|---|---|---|
| 1 | [package] | Add the `RDSession` target and test target. Dependencies: `RDTransport → RDProtocol, RDSecurity`; `RDSession → RDProtocol, RDTransport, RDSecurity, RDMedia`. Add the fixtures resource to `RDTransportTests`. | `Kit/Package.swift`, `Kit/Sources/RDSession/RDSession.swift`, `Kit/Tests/RDSessionTests/` |
| 2 | [package] | `ByteWriter` / `ByteReader`. Make `Frame` tolerant (`rawKind`, skip unknown, per-decoder limit). Add `StreamKind`. Update and extend frame tests, add fuzz tests. | `Kit/Sources/RDProtocol/Bytes.swift`, `Frame.swift`, `StreamKind.swift`; `Kit/Tests/RDProtocolTests/FrameTests.swift`, `FrameFuzzTests.swift`, `BytesTests.swift` |
| 3 | [package] | `ControlMessage` and its payload structs, JSON codec, `minSupportedProtocolVersion`. | `Kit/Sources/RDProtocol/ControlMessage.swift`, `ControlCodec.swift`; `Kit/Tests/RDProtocolTests/ControlMessageTests.swift` |
| 4 | [package] | `ClientHandshake`, `AgentHandshake`. | `Kit/Sources/RDProtocol/Handshake.swift`; `Kit/Tests/RDProtocolTests/HandshakeTests.swift` |
| 5 | [package] | `TLSIdentity` (PKCS#12 in-memory import), `PeerVerifier`, `InsecureAcceptAnyPeer`, `TLSConfiguration`, SHA-256 fingerprint from DER. Generate and commit the RSA fixture. | `Kit/Sources/RDSecurity/TLSIdentity.swift`, `PeerVerifier.swift`, `CertificateFingerprint.swift`; `Kit/Tests/RDSecurityTests/TLSIdentityTests.swift`; `Kit/Tests/RDTransportTests/Fixtures/test-identity.p12` |
| 6 | [package] | Replace the `Transport` protocol with the §3.2 set, `FramedStream`, and `InMemoryTransport`. | `Kit/Sources/RDTransport/Transport.swift`, `FramedStream.swift`, `InMemoryTransport.swift`; `Kit/Tests/RDTransportTests/InMemoryTransportTests.swift` |
| 7 | [package] | `QUICTransport`, `QUICOptions`, loopback tests. | `Kit/Sources/RDTransport/QUICTransport.swift`, `QUICOptions.swift`; `Kit/Tests/RDTransportTests/QUICLoopbackTests.swift` |
| 8 | [package] | Session skeleton with control channel only: handshake, ping/pong, bye, timeouts. `VideoSource` protocol and a fake. | `Kit/Sources/RDSession/AgentSession.swift`, `ClientSession.swift`, `VideoSource.swift`, `ClockOffset.swift`; `Kit/Tests/RDSessionTests/HandshakeSessionTests.swift` |
| 9 | [mac-app] [ios-app] | **Go/no-go gate.** Agent: `DevIdentityStore`, `AgentController`, `AgentModel`, a Listening toggle in the menu. iOS: host form, `SessionModel`, a screen showing handshake result and RTT. Run on Wi-Fi and on cellular over Tailscale. Apply the §7 fallback trigger here. | `Apps/MacAgent/MacAgent/DevIdentityStore.swift`, `AgentController.swift`, `AgentModel.swift`, `MacAgentApp.swift`; `Apps/iOS/RemoteDesktop/HostsView.swift`, `SessionModel.swift`, `SessionView.swift`; iOS `project.pbxproj` (`INFOPLIST_KEY_NSLocalNetworkUsageDescription`) |
| 10 | [package] | `VideoFrameHeader`, `EncodedFrame`, parameter-set section, `FrameGate`. | `Kit/Sources/RDMedia/VideoFrameHeader.swift`, `EncodedFrame.swift`, `FrameGate.swift`; `Kit/Tests/RDMediaTests/VideoFrameHeaderTests.swift`, `FrameGateTests.swift` |
| 11 | [package] | `FrameReorderBuffer`. | `Kit/Sources/RDMedia/FrameReorderBuffer.swift`; `Kit/Tests/RDMediaTests/FrameReorderBufferTests.swift` |
| 12 | [package] | `SampleBufferFactory` and encoder-output conversion. | `Kit/Sources/RDMedia/SampleBufferFactory.swift`, `EncodedFrame+CoreMedia.swift`; `Kit/Tests/RDMediaTests/SampleBufferFactoryTests.swift` |
| 13 | [package] | `H264Encoder` and the encode → decode round-trip test. | `Kit/Sources/RDMedia/H264Encoder.swift`; `Kit/Tests/RDMediaTests/H264EncoderTests.swift` |
| 14 | [package] | Video in the sessions: agent sends a stream per frame and honours `requestKeyframe`; client reads streams, reorders, emits `frames`, sends `stats`. Tests over in-memory and loopback QUIC with the fake source. | `Kit/Sources/RDSession/AgentSession.swift`, `ClientSession.swift`; `Kit/Tests/RDSessionTests/VideoSessionTests.swift`, `QUICSessionTests.swift` |
| 15 | [package] | `VideoDisplaySink`. | `Kit/Sources/RDMedia/VideoDisplaySink.swift` |
| 16 | [mac-app] | `ScreenRecordingPermission`, `ScreenCapturer`, `ScreenVideoSource`; wire into `AgentController`; menu status. | `Apps/MacAgent/MacAgent/ScreenRecordingPermission.swift`, `ScreenCapturer.swift`, `ScreenVideoSource.swift`, `AgentController.swift`, `MacAgentApp.swift` |
| 17 | [mac-app] | Debug loopback viewer; run the §6.3 acceptance check. | `Apps/MacAgent/MacAgent/LoopbackViewerWindow.swift`, `VideoDisplayView.swift` |
| 18 | [ios-app] | `VideoDisplayView`, full `SessionView` with stats overlay, background/foreground handling. **M1 done when this shows the Mac over Tailscale.** | `Apps/iOS/RemoteDesktop/VideoDisplayView.swift`, `SessionView.swift`, `SessionModel.swift`, `RemoteDesktopApp.swift` |
| 19 | [package] | `DatagramPacketizer` and tests. Off the M1 critical path; first used by audio (M8) and by the TCP/UDP fallback if triggered. | `Kit/Sources/RDMedia/DatagramPacketizer.swift`; `Kit/Tests/RDMediaTests/DatagramPacketizerTests.swift` |
| 20 | (docs) | Docs: README status and firewall/permission notes; PLAN decisions log (new Network API, stream per frame, JSON control plane, `RDSession`). | `README.md`, `docs/PLAN.md` |

## 9. What was verified, and how

Checked in the Xcode 27.2 SDKs (macOS 27.2, iOS 27.2), Swift 6.4.2:

- `Network.swiftinterface`: `NetworkListener`, `NetworkConnection`, `QUIC`, `QUICStream`, `QUICDatagram`,
  `openStream(directionality:)`, `inboundStreams`, `datagrams`, `QUIC.tls.localIdentity` / `certificateValidator` /
  `peerAuthentication`, `NWParametersBuilder` with `localEndpoint`, `localPort`, `serviceClass`, the QUIC tuning
  modifiers in §3.3, `keepalive`, `applicationError`, `negotiatedALPN`. No `cancel()` on `NetworkConnection`.
- VideoToolbox headers: `kVTVideoEncoderSpecification_EnableLowLatencyRateControl` and its documented behaviour,
  plus every property key in §4.2 and `kVTEncodeFrameOptionKey_ForceKeyFrame`.
- ScreenCaptureKit headers: every `SCStreamConfiguration` property in §4.1, `SCFrameStatus`, `SCStreamFrameInfo.status`.
- CoreMedia / AVFoundation: the H.264 parameter-set functions, the sample attachment keys,
  `AVSampleBufferDisplayLayer.sampleBufferRenderer`, and the iOS 27 deprecation of the classic enqueue calls.
- Security: `kSecImportToMemoryOnly`, `sec_identity_create`, `sec_trust_copy_ref`, `SecTrustCopyCertificateChain`.

Run on this Mac as a throwaway Swift 6 command-line package (loopback, not kept in the repo):

- QUIC listener and client in one process with an in-memory PKCS#12 identity and an accept-all validator;
  first echo within 10 ms of connecting; ALPN negotiated.
- Client-opened bidi stream echo; client-opened and **agent-opened** uni streams with FIN.
- 3,000 agent-opened uni streams × 20 KB with the client's initial uni-stream limit at 8: all delivered, in order, in 0.76 s.
- An inbound stream handed out of the `inboundStreams` handler remains readable after the handler returns.
- Datagram echo. `usableDatagramFrameSize` reported `0`, and 1,300- and 1,500-byte sends did not throw.
- `/usr/bin/openssl` (LibreSSL 3.3.6) RSA-2048 PKCS#12 imports in memory; its P-256 PKCS#12 crashes the import.

Not verified (all marked **[A]** above): anything on a real iPhone or over Tailscale; ScreenCaptureKit and the
encoder at runtime; keepalive values; listener teardown by task cancellation; binding to a `utun` address;
Local Network and ATS behaviour; the new `Receiver.enqueueImmediately` display path.

## 10. Open questions for the owner

**Answered 2026-12-02:** (1) M3 uses Apple's `swift-certificates`. (2) Listening is off by default in M1.
(3) Deprecated enqueue calls are fine until M4. (4) Request 60 fps by default, with a 30 fps toggle on the host form.

1. **Certificate generation in M3.** Pairing needs both devices to mint a certificate in-process (iOS has no
   `openssl`). Recommended: add Apple's `swift-certificates` to `RDSecurity` at M3. The alternative is a small
   hand-written X.509 DER encoder with no dependency. M1 is unaffected either way.
2. **Listening off by default in M1.** Because M1 has no auth and binds all interfaces, this doc makes the agent
   start with listening off. Say so if you would rather it start on.
3. **Deprecated display calls.** M1 knowingly uses the classic `sampleBufferRenderer` enqueue (deprecated in the
   iOS 27 SDK, so it will warn). Moving to `AVSampleBufferRenderSynchronizer` + `Receiver.enqueueImmediately` is
   proposed for M4 after a short test. Say so if warnings are unacceptable now.
4. **Default frame rate and size.** The doc requests 60 fps at the phone's native pixel size. On cellular that may
   be too much before adaptive bitrate exists (M4); a 30 fps toggle on the host form is a cheap hedge.

## 11. Implementation notes (steps 1–8)

Steps 1–8 are implemented. Where the code differs from the sections above, the code is right and this list says how.

**Network.framework behaviour found while implementing (all covered by `QUICLoopbackTests`):**

- **Closing.** `NetworkConnection` has no close call. Cancelling the task that runs `inboundStreams` is what
  cancels the connection, so `QUICConnection.close` does exactly that, and so does releasing the wrapper. This
  replaces the §3.5 note about dropping references.
- **Noticing the peer's close.** `inboundStreams` does not return when the peer goes away. The connection's
  state does change to `failed`, so `onStateUpdate` is what finishes our `inboundStreams` (throwing `connectionClosed`).
- **Cancelled reads.** Cancelling a task blocked in a stream `receive` closes only that stream, and the call
  returns an empty "end of stream" instead of throwing. The wrapper checks for cancellation after every receive.
- **`applicationError` needs a reason.** Setting it with a `nil` reason crashes inside Network.framework.
- **Listener handler.** A connection outlives the `listener.run` handler, so the handler only hands it over.
  Stopping the listener leaves existing connections open **[V]**.
- **Verifier refusal.** A refused certificate shows up as `waiting(.tls)`; `connect` treats that as a failure
  at once instead of waiting for the connect timeout.

**API differences from the sketches above:**

| Section | What changed |
|---|---|
| §2.4 | `Reject.Code` and `RequestKeyframe.Reason` are string-backed structs, so a value added later still decodes. `Reject.Code.timeout` is local only. `StartVideo.fps` is the client's choice (60 by default, 30 from the toggle) and `VideoConfig.fps` is what the agent actually runs. |
| §2.5 | `ClientHandshake` can run without video: `start(hello:request:)` takes an optional request, there is a `ready` state, and `requestVideo(_:)` asks later. `AgentHandshake` has a `startingVideo` state between `startVideo` and `videoStarted` / `videoFailed`. Both have `timedOut()`. |
| §3.2 | `TransportError` is the one error type. Added `withTimeout`, which returns on time even if the operation ignores cancellation. `InMemoryTransport` injects datagram loss; per-stream delay is added with the reorder tests in step 14. |
| §3.3 | Service class is not set yet. Keep-alive is 5 s. |
| §3.4 | `peerFingerprint` is read from the connection's TLS metadata. It is `nil` on the agent until clients present certificates (M3). |
| §5.1 | `ClientSession(transport:endpoint:configuration:)` and `AgentSession(connection:configuration:source:isBusy:)`. `run()` does not throw; it returns a `SessionEndReason`. `VideoSource` has `start`, `requestKeyframe` and `stop` only; the frame stream and `FrameGate` join it in step 14. |
| §6.2 | The fixture identity is copied into the three test targets that need it. Root `.gitignore` has a narrow exception for `Tests/**/Fixtures/*.p12`. |


### 11.1 Steps 10–15 (video in the package)

Steps 10–15 are implemented. Again the code is right where it differs from the sections above.

| Section | What changed |
|---|---|
| §4.2 | `H264Encoder` is a plain class, not `Sendable`: one owner (the capture pipeline) calls `encode(_:timestamp:forceKeyframe:onOutput:)`. The per-frame callback gets `.frame(EncodedFrame)`, `.dropped` or `.failed(error)` and runs on a VideoToolbox thread. `H264Encoder.isSupported` gates the hardware tests. Default bitrate is 0.07 bits per pixel per frame, clamped to 2–20 Mbit/s. |
| §4.3 | The source leaves `streamID`, `epoch` and `frameID` at their defaults. **`AgentSession` stamps them when it sends**: frame IDs start at 0 for the session and stay contiguous across video restarts, so a capture the gate skipped never leaves a hole on the wire. The agent sends frames one after another (one stream each, a single `send` with FIN); a slow network therefore fills the gate and the source skips captures. Each `VideoSource.start` gets a fresh `FrameGate`. |
| §4.4 | The receiver accepts at most 8 MiB per frame (`VideoFrameCoding.maxFrameSize`). A frame the agent cannot encode for the wire is skipped and the source is asked for a keyframe. |
| §4.5 | `FrameReorderBuffer` defaults are more patient than first written: hold up to 30 frames, wait 500 ms, repeat a keyframe request every 1 s. A large keyframe is routinely overtaken by the small frames after it, and giving up early costs another keyframe. A keyframe at or after the expected ID resynchronises at once. While waiting for a keyframe, later frames are kept (bounded) in case they follow it. The client does not filter by epoch; ordering by frame ID is enough. |
| §4.5 | `ClientSession.frames` holds at most 120 frames for a slow consumer (`frameBufferLimit`). When it is full, new frames are discarded and a keyframe is requested, instead of letting the queue grow. |
| §4.5 | `VideoDisplaySink` is `@MainActor`, because `AVSampleBufferDisplayLayer.sampleBufferRenderer` is main-actor isolated in this SDK. `enqueue(_:)` returns `.displayed` or `.needsKeyframe`; the app forwards the latter as `session.requestKeyframe(.decodeError)`. The deprecated calls (`enqueue`, `flush`, `status`, `requiresFlushToResumeDecoding`) are in three private functions. They warn only when building for iOS 27; the macOS 26 build is clean. |
| §4.6 | Latency is measured when the app calls `ClientSession.noteDisplayed(_:)` after enqueueing a frame, using the clock offset from ping/pong. |
| §5.1 | `VideoSource.start(_:gate:)` returns a `VideoStream` struct (`config`, `frames`). `requestKeyframe(_:)` keeps its `RequestKeyframe` argument. `ClientSession.Event` is unchanged (apps switch over it exhaustively); video statistics come from the `stats` stream and the `videoStats` property instead of a new event case. `ClientSession.requestKeyframe(_:)` also withholds frames until the keyframe arrives and is rate limited. |
| §3.2 | `InMemoryTransport.Options.streamDelay` announces a stream late, which is how the session tests produce reordering and gaps. |


## 12. Step 9 go/no-go result (2026-12-02): GO

iPhone Duo → MacBook Pro over Tailscale (`100.94.237.0:7300`), real devices. Handshake and pings worked on
Wi-Fi. Turning Wi-Fi off mid-session moved the phone to cellular and **the QUIC connection survived the switch**
(connection migration through the Tailscale tunnel), so the TCP + UDP fallback is not needed. A fresh connect that
starts on cellular was not tried separately. Proceed with video (steps 10–18).

## 13. M1 acceptance (2026-12-02): DONE

iPhone Duo → MacBook Pro over Tailscale on real hardware: **2034×1326, 60 fps, H.264**, capture-to-display
latency **20–60 ms**, RTT **15–40 ms**. Wi-Fi → cellular switch, background/foreground and rotation all worked.
Mac-only checks: self-test ~55 fps at 1838×1200 with ~10 ms capture-to-receive; iOS Simulator over loopback
60 fps with ~7 ms latency.

Known follow-ups (not blocking M1):
- When the agent can't start video (e.g. no Screen Recording permission) the client waits in `startingVideo`
  forever; it should get a `videoFailed`-style control message and show an error.
- RTT reads high (~250 ms) for the first second or two of a session while capture and the encoder start.
- Step 19 (`DatagramPacketizer`) is deferred to M8 / the fallback, as planned.
- Screen Recording had to be added by hand with **+** in System Settings; the agent was not listed automatically.
