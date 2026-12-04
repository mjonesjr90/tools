# M4 design: Feels native

Status: proposed. Scope: milestone M4 of [PLAN.md](PLAN.md) (§2.3 encode and cursor, §2.4 video, zoom, lifecycle
and stats, §3 direct vs. relay). Builds on [M1-DESIGN.md](M1-DESIGN.md) §4 (video pipeline),
[M2-DESIGN.md](M2-DESIGN.md) §2 and §4.6 (cursor reports, `ViewportMapping`, the M4 slots) and
[M3-DESIGN.md](M3-DESIGN.md) (pairing; nothing in M4 weakens it).

**Done when:** the stream is HEVC where both sides can; the bitrate, frame rate and (last) resolution follow the
link, on Wi-Fi, on 5G and through a DERP relay; the pointer is drawn on the phone and moves with the finger, not
with the video; the picture is pixel-exact when unzoomed and gains real detail when pinched in; coming back to the
app shows the Mac in well under a second; and an overlay says what the link is doing.

**Constraint that shapes the order:** the owner is away from the Mac and cannot install a new iPhone build until
TestFlight exists. So M4 lands in two halves. **Half A (steps 1–13) is package + Mac agent only**, is tested with
`swift test` and the agent's loopback viewer, and already improves the **installed M3 iPhone build** (§9.3).
**Half B (steps 14–19) is the iOS app**, written and Simulator-tested against the local agent, and accepted on
the device once a build can be delivered.

**Not in M4, but given a slot here:** capture cropping while zoomed (`SCStreamConfiguration.sourceRect`), changing
the Mac's display mode for the session, QUIC datagrams for cursor reports, long-term-reference frames, the Duo
input deck (M5), display switching (M6), TestFlight itself (PLAN M11; see §11 Q6).

Markers: **[V]** = **verified** against the Xcode 27.2 SDKs (macOS 27.2, iOS 27.2) by header or swiftinterface, or
by running code on this Mac (M5 Pro; §12 says which). **[A]** = **assumed**; the step that first uses it confirms it.

## 1. Decisions at a glance

| Topic | Decision |
|---|---|
| Protocol version | **Stays `1`, deliberately.** Everything is additive and negotiated: codec names in `Capabilities.videoCodecs`, three new feature strings, two new control messages, optional JSON fields, one new input-stream message, two header flag bits. An M3 client and an M4 agent interoperate in both directions (§2.6). |
| Codec | **HEVC Main, 8-bit 4:2:0**, low-latency rate control, when the client lists `"hevc"`; else H.264 exactly as today. The low-latency HEVC encoder exists on this Mac and its output decodes **[V, run]**. No 4:4:4: VideoToolbox has no HEVC 4:4:4 profile constant **[V]**; sharp text comes from resolution (§6). |
| Encoder type | `H264Encoder` becomes **`VideoEncoder`** (codec in its configuration, `setBitrate`, `setFrameRate`). A typealias keeps the Mac app building until its step. |
| Rate control | A pure **`RateController`** in `RDMedia`, driven by `AgentSession` every 250 ms from **agent-side signals first** (frames refused by the `FrameGate`, encoder-output → send-complete delay, bytes sent) plus the client's existing 1 Hz `ClientStats` (latency, RTT). Output: bitrate, then 60 → 30 fps, then a resolution step. **No client change needed**, so the M3 phone gets it. |
| Bitrate changes | `kVTCompressionPropertyKey_AverageBitRate` set on the live session; takes effect within about half a second on both encoders **[V, run]**. No encoder restart, no keyframe. |
| Path awareness | The agent asks the Tailscale CLI whether the peer is direct or relayed (`CurAddr` / `Relay` in `status --json` **[V, run]**) and lowers the ceiling on a relay. The phone (M4 build) reports Wi-Fi / cellular / Low Data Mode in `ClientStats` and may send a ceiling in `StartVideo.maxBitrate`. |
| Cursor | Client opts in with feature `"cursor"` and `StartVideo.cursor = "local"`. The agent then captures with `showsCursor = false`, sends the **shape** as input-stream message `0x82` (PNG + hot spot, cached by ID) and the existing reports gain a `shapeID`. The client draws at *report + unacknowledged moves*. Shape source: `NSCursor.currentSystem`, **deprecated but working on macOS 27.2 [V, run]**; arrow fallback (§5.2, §11 Q2). |
| Scaling | Unzoomed: one video pixel per device pixel (request the **view's** pixel size, not the screen's; pixel-align the layer). Zoomed: the client re-requests a larger box (existing `startVideo` reconfigure) up to the Mac's native pixels. Agent reports the display's point size and native pixel size in `VideoConfig`. |
| Pinch-zoom | Local, in the pure layer: `ViewportController` (zoom, pan, clamp, follow the cursor) and a pinch output from both touch interpreters. The video layer's frame becomes `ViewportMapping.pictureRect`. Input mapping already goes through `ViewportMapping`, so nothing on the wire changes. |
| Fast reconnect | Four independent pieces: the agent lets **the same paired device take over** its own stale session instead of answering `busy`; the agent keeps capture **warm for 20 s** after a session; the client pipelines `hello` + `startVideo`, keeps the connection through short backgrounding (`stopVideo`), and reconnects by itself with backoff. The first two help the M3 build. TLS resumption / 0-RTT is **not** used: the `QUIC` options type exposes neither **[V]**. |
| Stats | New `agentStats` control message, 1 Hz: target and actual bitrate, encoded fps, skipped frames, path, rate-controller state. The agent's menu shows the same. The iOS overlay gets a compact and a detailed form. |
| Modules | No new package product, **no `project.pbxproj` package edits**. New files only in existing targets. |
| Agent updates while the owner is away | Each Mac step is deployed with a self-test and an automatic rollback to the previous agent build (§13 R1). This is the one blocking risk. |

## 2. Wire protocol (`RDProtocol`, `RDMedia`)

All of §2 lands in step 1 so both apps can build against the types at once.

### 2.1 Capabilities and features

| Name | Where | Meaning |
|---|---|---|
| `"hevc"` | `Capabilities.videoCodecs`, both sides, most preferred first | Can encode (agent) or decode (client) HEVC Main 8-bit. |
| `"cursor"` | `features`, both sides | Agent: can hide the cursor in the video and send shapes. Client: draws the pointer itself. |
| `"stopVideo"` | `features`, agent | The agent understands `stopVideo`. |
| `"agentStats"` | `features`, client | The client wants `agentStats`. |

```swift
extension Capabilities {
    public static let cursorFeature = "cursor", stopVideoFeature = "stopVideo", agentStatsFeature = "agentStats"
}
```

Codec choice (agent, pure function in `RDProtocol`, tested):

```swift
/// `requested` if the client lists it and the agent supports it; else the first of the client's
/// list the agent supports; else "h264".
public func negotiateCodec(requested: String, client: [String], agent: [String]) -> String
```

An M3 client lists `["h264"]` and requests `"h264"`, so it gets H.264 from any agent. An M4 client against an
M3 agent requests `"hevc"`, gets `VideoConfig.codec == "h264"` (the M3 agent ignores the field) and decodes
H.264. The client must therefore follow what arrives, not what it asked for (§2.5).

### 2.2 Control messages (JSON)

New optional fields decode as `nil` from an older peer and are ignored by an older peer (Codable drops unknown
keys **[V: existing `ControlMessageTests`]**). New message types decode as `.unknown` on an older peer and are
ignored by both handshakes **[V: code]**.

| Message | Change |
|---|---|
| `StartVideo` | `+ cursor: String?` (`"video"` default, `"local"`), `+ maxBitrate: Int?` (client's ceiling, bits/s; `nil` = agent decides). |
| `VideoConfig` | `+ displayWidthPoints: Int?`, `+ displayHeightPoints: Int?`, `+ nativeWidth: Int?`, `+ nativeHeight: Int?` (the display's full pixel size), `+ cursor: String?` (what the agent actually does). `bitrate` is now the *starting* target. |
| `ClientStats` | `+ network: String?` (`"wifi"`, `"cellular"`, `"wired"`, `"other"`), `+ constrained: Bool?` (Low Data Mode). |
| `stopVideo` **new**, client → agent | `{ streamID }`. The agent stops the source and returns to `ready`; the session, input stream and pings stay. `startVideo` resumes. Sent only if the agent lists `"stopVideo"`. |
| `agentStats` **new**, agent → client | Below. 1 Hz while streaming, only if the client lists `"agentStats"`. |
| `Bye` | `+ static let replaced = "replaced"` (the same device connected again). |

```swift
public struct StopVideo: Sendable, Equatable, Codable { public var streamID: UInt8 = 1 }

public struct AgentStats: Sendable, Equatable, Codable {
    public struct Path: RawRepresentable, Sendable, Hashable, Codable {     // open set, like Reject.Code
        public static let direct = Path(rawValue: "direct"), relay = Path(rawValue: "relay"),
                          local = Path(rawValue: "local"), unknown = Path(rawValue: "unknown")
    }
    public var targetBitrate: Int          // what the rate controller asked the encoder for, bits/s
    public var sentBitrate: Int            // bytes actually sent over the last second × 8
    public var encodedFps: Double          // frames sent over the last second
    public var targetFps: Int
    public var framesSkipped: UInt64       // refused by the FrameGate (network behind), session total
    public var framesDroppedByEncoder: UInt64
    public var sendDelayMs: Double         // encoder output → send returned, worst of the last second
    public var scale: Double               // resolution step in use: 1, 0.75 or 0.5
    public var path: Path
    public var relayRegion: String?        // DERP region code when relayed ("nyc")
    public var state: String               // RateController.State raw value, for the overlay
    public var transportRttMs: Double?     // QUIC's own smoothed RTT, when the stack reports it
    public var retransmitPercent: Double?
}

extension ControlMessage { case stopVideo(StopVideo); case agentStats(AgentStats) }
```

`ControlMessage` gains two cases. Both apps switch over it only inside the package's handshakes, so no app code
breaks. `AgentHandshake`: `stopVideo` in `streaming` / `startingVideo` → state `ready`, action
`.stopVideo`; elsewhere ignored. `ClientHandshake`: `stopVideo()` → state `ready(ack)`; `agentStats` → ignored
by the state machine, surfaced by the session.

### 2.3 Pipelined start

`ClientHandshake.start(hello:request:)` returns **both** `hello` and `startVideo` at once when a request is
given, and on `helloAck` moves straight to `awaitingConfig` without sending again. The control stream is ordered,
so any agent since M1 sees `hello` first and handles `startVideo` in `ready` **[V: `AgentHandshake` code]**; a
refused hello leaves `startVideo` ignored in `failed`. Saves one round trip per connect.
`ClientSession.Configuration.pipelineStart` (default `true`) keeps the old order available for a test.

### 2.4 Input stream (binary)

| Type | Name | Body | Notes |
|---|---|---|---|
| `0x81` | `cursor` | existing 9 bytes `+ shapeID: u16` | Appended. An M3 client ignores trailing bytes **[V: `InputCodecTests`]**. `0` = unknown shape (draw the arrow). Only meaningful after the shape with that ID was sent. |
| `0x82` | `cursorShape` | `shapeID: u16, width: u16, height: u16, hotX: u16, hotY: u16, pixelsPerPoint: u8, pngLength: u32, png` | Agent → client. Sizes and hot spot in image pixels. Sent once per shape per session, before the first report that names it. Only to a client with `"cursor"`. |

```swift
public struct CursorReport { …existing…; public var shapeID: UInt16 = 0 }
public struct CursorShape: Sendable, Equatable {
    public var id: UInt16
    public var width: Int, height: Int, hotX: Int, hotY: Int      // image pixels
    public var pixelsPerPoint: Int                                // 1 or 2: Mac pixels of the image per Mac point
    public var png: Data
}
extension InputCodec {
    public static let maxShapeBytes = 64 * 1024     // PNG; the agent downsizes anything over 256 px a side
    public static func encode(_ shape: CursorShape) throws -> Frame
    public static func decodeShape(_ frame: Frame) throws -> CursorShape?    // nil for another type
}
```

`InputCodec.maxPayloadSize` (1024) stays the limit for client → agent frames. The client reads the agent's
direction with a 72 KiB frame limit. IDs are per session, assigned by the agent, at most 32 live (the agent
re-sends a shape whose ID it reuses).

### 2.5 Video frame header

`flags` bits 4–5 carry the codec: `0` = H.264, `1` = HEVC, `2–3` reserved. Readers that predate M4 never see
HEVC, and `Flags` is an `OptionSet` that keeps unknown bits **[V: code]**.

```swift
public enum VideoCodec: String, Sendable, CaseIterable { case h264, hevc }
public struct EncodedFrame { …existing…; public var codec: VideoCodec = .h264 }   // parameterSets: HEVC = [VPS, SPS, PPS]
extension VideoFrameHeader.Flags { public static let codecMask = Flags(rawValue: 0x30) }
```

The frame is self-describing on purpose: `videoConfig` travels on the control stream and frames on their own
streams, so a frame of a new epoch can be read before its config. `SampleBufferFactory` therefore picks the
codec **from the frame** and rebuilds its format description when the codec or the parameter sets change.
`SampleBufferFactory.init()` and `VideoDisplaySink.init(layer:)` lose their `codec` argument (kept with a
default for one step so the apps keep compiling).

### 2.6 Compatibility matrix

| Client | Agent | Result |
|---|---|---|
| M3 | M4 | H.264; adaptive bitrate, fps and resolution steps (the M3 client follows a new `videoConfig` and new parameter sets already **[V: code, A: on device]**); cursor in the video; `busy` replaced by takeover; warm restart. No `agentStats`, no shapes. |
| M4 | M3 | H.264 (agent ignores `codec`), fixed bitrate, cursor in the video (`VideoConfig.cursor == nil` → the client draws none), no `stopVideo` (client disconnects on background as M3 does), no `agentStats` (overlay shows the client's own numbers). |
| M4 | M4 | Everything. |

`RDProtocolTests` pins this with frozen copies of the M3 JSON shapes (step 1).

## 3. Encoder (`RDMedia`)

### 3.1 `VideoEncoder`

```swift
public final class VideoEncoder {                         // not Sendable; one owner, as H264Encoder today
    public struct Configuration: Sendable, Equatable {
        public var codec: VideoCodec
        public var width: Int, height: Int, fps: Int
        public var bitrate: Int
        public init(codec: VideoCodec = .h264, width: Int, height: Int, fps: Int, bitrate: Int? = nil)
        /// Quality ceiling: 0.07 bits per pixel per frame for H.264, 0.05 for HEVC, within 2–20 Mbit/s.
        public static func defaultBitrate(codec: VideoCodec, width: Int, height: Int, fps: Int) -> Int
    }
    public enum Output: Sendable { case frame(EncodedFrame), dropped, failed(VideoEncoderError) }

    public private(set) var configuration: Configuration
    public static func isSupported(_ codec: VideoCodec) -> Bool          // creates a tiny session once, cached
    public init(configuration: Configuration) throws(VideoEncoderError)
    public func encode(_ pixelBuffer: CVPixelBuffer, timestamp: MediaTimestamp, forceKeyframe: Bool = false,
                       onOutput: @escaping @Sendable (Output) -> Void) throws(VideoEncoderError)
    public func setBitrate(_ bitsPerSecond: Int) throws(VideoEncoderError)
    public func setFrameRate(_ fps: Int) throws(VideoEncoderError)
    public func finish()
    public func invalidate()
}
@available(*, deprecated, renamed: "VideoEncoder") public typealias H264Encoder = VideoEncoder
```

| Property | H.264 | HEVC |
|---|---|---|
| Codec type, specification | `kCMVideoCodecType_H264`, `EnableLowLatencyRateControl: true` (as M1) | `kCMVideoCodecType_HEVC`, **same specification**. Creates `com.apple.videotoolbox.videoencoder.hevc.rtvc` **[V, run]**. |
| `ProfileLevel` | `H264_High_AutoLevel` | `kVTProfileLevel_HEVC_Main_AutoLevel` **[V, run]** |
| `RealTime`, `AllowFrameReordering = false`, `ExpectedFrameRate`, `MaxKeyFrameInterval = Int32.max` | as M1 | accepted **[V, run]**; one IDR at the start, then only when forced **[V, run]** |
| `AverageBitRate` | initial and live | initial and live **[V, run]** |
| `DataRateLimits` | `[1.5 × bitrate / 8 bytes, 1 s]`, re-set with every bitrate change, not required | accepted by both low-latency encoders **[V, run]**; whether it tightens bursts beyond `AverageBitRate` did not show in the spike **[A]** |
| `MaxFrameDelayCount = 0`, `PrioritizeEncodingSpeedOverQuality` | not required (today's code) | both return `-12900` (unsupported) on the HEVC low-latency encoder, and the second on H.264 too **[V, run]**; they stay "not required" |
| Colour | 709, as M1 | same |

What the spike on this Mac showed (2034×1326, 60 fps, synthetic frames; §12):

- **HEVC needs fewer bits for the same screen content.** Scrolling text-like content with rate control not
  binding: H.264 4.7 Mbit/s, HEVC 3.0 Mbit/s. Encode time is the same (median 7.0 vs 7.2 ms).
- **Native Retina sizes are near the 60 fps limit.** 3024×1964: 13.5 ms per frame; 3456×2234: 16.9 ms. So a
  stream above 5 megapixels is capped at 30 fps by the agent (§4.3).
- **Keyframes are large and barely follow the bitrate.** 207–221 KiB at 2034×1326 for text content, 326 KiB at
  3024×1964. On a 2 Mbit/s link one keyframe is about a second. So M4 avoids keyframes (no encoder restart for a
  bitrate or fps change) and treats each resolution step as expensive.
- **The low-latency rate controller drops frames by itself** when the budget is too small for the content
  (`.dropped`, already handled). Frame rate therefore degrades gracefully inside the encoder before our controller
  reacts.
- **Do not set `MaxAllowedFrameQP`.** It is accepted, but the encoder then drops most frames to honour it
  **[V, run]**. `MinAllowedFrameQP` around a forced keyframe shrank it by only 10 %; not used.
- **Long-term reference frames** (`EnableLTR`) are accepted by the HEVC encoder **[V, run]** but not used: frames
  travel on reliable streams and are never lost, only late.

HEVC parameter sets: read with `CMVideoFormatDescriptionGetHEVCParameterSetAtIndex` (three sets, NAL types 32,
33, 34, NAL length 4 **[V, run]**), rebuilt on the client with `CMVideoFormatDescriptionCreateFromHEVCParameterSets`
(iOS 11+ **[V]**); the rebuilt description decodes all frames in a `VTDecompressionSession` **[V, run, macOS]**.

Decode on the phone: `AVSampleBufferDisplayLayer` takes HEVC sample buffers the same way as H.264;
`VTIsHardwareDecodeSupported(kCMVideoCodecType_HEVC)` exists on iOS **[V]** and is true on this Mac **[V, run]**;
true on the iPhone Duo, and no worse in decode latency than H.264, **[A]** until step 14 (the app keeps an
"H.264 only" switch for the A/B).

### 3.2 `FrameGate` counters

The gate already sees every skip. It now counts them, so the session needs nothing new from the source:

```swift
extension FrameGate {
    public struct Counters: Sendable, Equatable { public var entered: UInt64, refused: UInt64, abandoned: UInt64 }
    public var counters: Counters { get }
    public func leave(abandoned: Bool)      // the source passes true when the encoder dropped or failed the frame
}
```

## 4. Adaptive bitrate

### 4.1 Signals

Video goes agent → client on reliable streams, one after another. Congestion therefore shows up **on the agent
first**: `send` takes longer, the gate fills, captures are refused. That makes agent-only control possible.

| Signal | Source | Available with an M3 client |
|---|---|---|
| Frames refused by the gate, as a share of frames offered | `FrameGate.counters` | yes |
| Send delay: encoder output → `send` returned | `AgentSession.sendFrames` | yes |
| Bytes sent per interval (the link's delivered rate while congested) | `AgentSession.sendFrames` | yes |
| Capture-to-display latency, RTT | `ClientStats`, 1 Hz | yes (already sent) |
| Network kind, Low Data Mode | `ClientStats.network`, `.constrained` | no (M4 client) |
| QUIC smoothed RTT, retransmitted bytes | `NetworkConnection.dataTransferReport()` **[V: swiftinterface]**; that it works on a QUIC connection and can be asked every second **[A]** | yes, if it works; the controller treats it as optional |
| Direct or relayed | `tailscale status --json` peer entry | yes |

### 4.2 `RateController` (`RDMedia`, pure, injected time)

```swift
public struct VideoRate: Sendable, Equatable { public var bitrate: Int, fps: Int, scale: Double }   // scale: 1, 0.75, 0.5

public struct RateController: Sendable {
    public struct Limits: Sendable, Equatable {
        public var minBitrate = 400_000
        public var maxBitrate: Int                 // min(quality ceiling, client ceiling, path ceiling)
        public var startBitrate: Int               // first connect: min(maxBitrate, 4 Mbit/s); later: last good value
        public var maxFps = 60
        public var allowsScaleSteps = true
    }
    public struct Sample: Sendable {
        public var time: Duration                  // since the stream started
        public var sentBytes: Int
        public var framesOffered: Int, framesRefused: Int, framesDroppedByEncoder: Int
        public var sendDelayMs: Double             // worst in the interval
        public var clientLatencyMs: Double?        // set only in the interval a ClientStats arrived
        public var rttMs: Double?
        public var retransmitFraction: Double?
    }
    public enum State: String, Sendable { case rampUp, steady, backoff, floor }

    public init(limits: Limits, frameInterval: Duration)
    public private(set) var rate: VideoRate
    public private(set) var state: State
    public private(set) var lastReason: String     // "gate 31% refused", "latency +140 ms", "probe", …
    public mutating func setLimits(_ limits: Limits) -> VideoRate?
    public mutating func update(_ sample: Sample) -> VideoRate?      // nil = keep the current rate
}
```

Rules (constants are named properties so tests and tuning can change them):

- **Overuse** in an interval if any of: refused / offered > 15 % (with at least 4 offered); send delay > max(2 frame
  intervals, 40 ms); client latency more than max(60 ms, 50 %) above its 20-second minimum; retransmit fraction
  > 5 %.
- **Decrease** on overuse: `bitrate = max(minBitrate, 0.75 × min(bitrate, delivered))`, where `delivered` is the
  sent rate over the last second. Then no further decrease for 1.5 s (the encoder needs about 0.5 s to follow,
  **[V, run]**) and no increase for 4 s.
- **Increase** when there was no overuse for 1 s **and** the encoder is using at least 70 % of the target (a
  static screen sends almost nothing; growing the target then would be blind): `rampUp` × 1.25 per second until
  the first overuse or the ceiling, afterwards `steady` × 1.08.
- **Frame rate:** below 0.012 bits per pixel per frame at 60 fps the rate becomes 30 fps; back to 60 above twice
  that for 5 s. Low Data Mode and a relayed path start at 30.
- **Resolution** (`scale`): only at `minBitrate` and 30 fps with overuse for 5 s → 0.75, then 0.5. Back up after
  30 s without overuse above twice the minimum. Each step costs a keyframe, hence the long timers.
- **Ceilings** (`Limits.maxBitrate`): the quality ceiling of §3.1; the client's `maxBitrate`; relayed path
  3 Mbit/s **[A: DERP throughput is not measured yet]**; `cellular` without a client ceiling 8 Mbit/s;
  `constrained` 1.5 Mbit/s (§11 Q3).

### 4.3 In the sessions (`RDSession`)

```swift
public protocol VideoSource: Sendable {
    …existing…
    /// Change the encoder's target and the capture frame rate of the running stream. No keyframe, no epoch change.
    func setRate(bitrate: Int, fps: Int) async
}
extension VideoSource { public func setRate(bitrate: Int, fps: Int) async {} }      // fakes and M3-style sources

extension AgentSession.Configuration {
    public var rateControl: RateControlPolicy = .fixed          // .fixed = M3 behaviour
}
public enum RateControlPolicy: Sendable {
    case fixed
    case adaptive(maxBitrate: Int?, minBitrate: Int = 400_000)  // nil = quality ceiling only
}
extension AgentSession {
    public nonisolated let agentStats: AsyncStream<AgentStats>  // newest only; for the menu and the log. Always published.
    public func setPath(_ path: AgentStats.Path, relayRegion: String?)      // from the app's Tailscale poll
    public func setTransportReport(rttMs: Double?, retransmitFraction: Double?)   // from the transport, optional
}
```

- `AgentSession.startVideo` rewrites the request before the source sees it: `codec = negotiateCodec(…)`,
  `cursor = "local"` only if both sides list `"cursor"`, and `maxWidth/maxHeight` multiplied by the current
  `scale`. The source stays a thin executor.
- A 250 ms timer builds a `Sample`, calls `update`, and on a change calls `source.setRate` (bitrate, fps) or,
  for a `scale` change, `source.start(scaledRequest, gate:)`: the **existing reconfigure path** (new epoch, new
  `videoConfig`, keyframe).
- `AgentStats` is published locally always and sent to the client at 1 Hz when it lists `"agentStats"`.
  `AgentSession.Event` is **not** changed (the Mac app switches over it).
- The last good bitrate per (device fingerprint, path kind) is remembered in memory by the app and passed back
  as the start value (`RateControlPolicy` carries it in step 6's final shape: `startBitrate: Int?`).
- A stream above 5 megapixels gets `maxFps = 30` (§3.1).

`TransportConnection` gains an optional report so the session does not import Network:

```swift
public struct TransportReport: Sendable, Equatable { public var smoothedRttMs: Double?, retransmitFraction: Double? }
extension TransportConnection { public func report() async -> TransportReport? { nil } }    // QUICConnection overrides
```

### 4.4 Testing rate control without a phone

- `InMemoryTransport.Options.bytesPerSecond` (and `latency`): a send returns only as fast as the simulated link
  drains. Session tests then show: the target falls under a throttle, recovers when it lifts, never grows on a
  static source, steps fps then scale at the floor, and honours `maxBitrate`.
- **`ThrottledTransport`** (`RDTransport`): a decorator over any `Transport` that paces `send` on the streams it
  hands out (`bytesPerSecond`, `latency`, `jitter`). The loopback viewer wraps `QUICTransport` in it and offers
  "Wi-Fi / 5G good / 5G poor / relay" presets, so the real capture, encoder and controller run against a slow link
  on one Mac. Network Link Conditioner is not relied on: whether it shapes loopback traffic is **[A]**.

## 5. Local cursor

### 5.1 Position: prediction (`RDInput`, pure)

M2 already sends what is needed: every input event has a `seq`, relative moves are **Mac points after client-side
acceleration**, and each report carries `ackSeq`. So the client can compute exactly where the Mac will put the
pointer.

```swift
public struct CursorPredictor: Sendable {
    public init()
    public mutating func setDisplay(pointSize: CGSize)                 // VideoConfig.displayWidthPoints / HeightPoints
    public mutating func sent(seq: UInt32, _ event: InputEvent)        // every event, when it is given its seq
    public mutating func received(_ report: CursorReport)
    public var position: (x: Double, y: Double)? { get }               // normalized 0…1 on the streamed display, clamped
    public var isVisible: Bool { get }                                 // report.visible && report.onStreamedDisplay
    public var shapeID: UInt16 { get }
}
```

`position` = last report + the sum of relative moves with `seq > ackSeq` (÷ display point size), or the newest
unacknowledged absolute move. Moves still merged in the `InputOutbox` (no `seq` yet) are added by the session.
The pending list is bounded (512); on overflow or a report older than 1 s the predictor falls back to the report.

```swift
extension ClientSession {
    public struct CursorState: Sendable, Equatable { public var x: Double, y: Double; public var visible: Bool; public var shapeID: UInt16 }
    public nonisolated var cursor: CursorState? { get }                // lock-protected; read once per display frame
    public nonisolated func cursorShape(_ id: UInt16) -> CursorShape?  // session cache
    public nonisolated var isCursorLocal: Bool { get }                 // VideoConfig.cursor == "local" for the current epoch
}
```

`ClientSession.Event` is unchanged; `.cursor(CursorReport)` keeps firing for the existing input statistics.

Limits, accepted for M4: the pointer is drawn even when the Mac hides it (typing, full-screen video), because no
supported API reports that; and a cursor moved on the Mac itself follows at report rate. Reports stay on the
reliable input stream; moving them to datagrams (M2 §6) waits until the phone shows it is needed.

### 5.2 Shape (agent)

ScreenCaptureKit has **no cursor-shape API**: its only cursor controls are `showsCursor` and `showMouseClicks`
**[V: every header in the framework]**. The options:

| Source | State |
|---|---|
| `NSCursor.currentSystem` | Deprecated ("will always be `nil` in a future version of macOS" **[V: header]**). On macOS 27.2 it returns the system cursor with its hot spot and 1×/2×/5×/10× representations in under 1 ms from a process that is not frontmost **[V, run]**. That it tracks other apps' cursors (I-beam, resize) is **[A]** until step 11. |
| Private CoreGraphics cursor calls | Not used. |
| No shape: always draw an arrow | The fallback when the call returns `nil`. |

```swift
// RDSession
public struct CursorImage: Sendable, Equatable {
    public var png: Data
    public var width: Int, height: Int, hotX: Int, hotY: Int, pixelsPerPoint: Int
}
public protocol CursorShapeSource: Sendable {
    /// The current system cursor, or nil if unknown. Called at up to 30 Hz; must not block.
    func currentCursor() -> CursorImage?
}
extension AgentSession { init(…existing…, cursorShapes: (any CursorShapeSource)? = nil) }
```

`InputReceiver` owns the ID table (`CursorImage` → ID, 32 entries, least recently used out): on each report it
asks the source, sends `cursorShape` if the image is new, and stamps `shapeID`. While the stream is in local-cursor
mode the report poll runs at 30 Hz (today it follows the watchdog interval), so a pointer moved on the Mac itself
or a shape change still shows promptly. Without a source, or when it returns `nil`, `shapeID` is `0` and the
client draws its built-in arrow. The agent advertises `"cursor"` only when a source was given.

Mac app: `SystemCursorShapeSource` polls `NSCursor.currentSystem` on the main actor at 15 Hz **only while a
local-cursor stream runs**, picks the 2× representation, encodes PNG with ImageIO, and keeps the latest in a
`Mutex`. The deprecated call sits in one function.

### 5.3 Capture

`ScreenVideoSource` sets `showsCursor = (request.cursor != "local")`. A change between restarts rides on the new
`SCStreamConfiguration`; no live toggle is needed because the mode only changes with a `startVideo`.
`VideoConfig.cursor` echoes the mode, per epoch, so the client never draws a second pointer over one in the video.

### 5.4 Drawing (iOS, and the loopback viewer)

A `CALayer` above the video layer, moved from a `CADisplayLink` with actions disabled: position =
`viewport.viewPoint(x, y)` minus the hot spot; size = image points × `max(pictureScale, 0.6)`, where
`pictureScale` is view points per Mac point. The floor keeps the pointer findable on a phone, where the unzoomed
picture shows a Mac point at about 0.45 view points. In direct-touch mode the pointer is drawn only after the
first report following a touch (it jumps to the finger anyway).

## 6. Retina-aware scaling

Today the client asks for its **screen's** native pixel box and the agent fits the display's native pixels into
it: 3024×1964 → 2034×1326 on the Duo. Unzoomed and full-screen that is already one video pixel per device pixel.
M4 fixes the three places where it is not:

1. **Ask for the view, not the screen.** `maxWidth × maxHeight` = the picture view's size in points ×
   `UIScreen.nativeScale` **[V]**, re-requested 400 ms after the view settles (rotation, keyboard overlay, and
   M5's fold). Fewer pixels to encode when the view is smaller, and still 1:1.
2. **Pixel-align the layer.** The video layer's frame is `pictureRect` rounded to device pixels, so an unzoomed
   picture is not resampled by half a pixel.
3. **More pixels when zoomed.** At zoom *z* the box is view pixels × *z*, quantised to steps (1, 1.5, 2, native)
   and capped at `VideoConfig.nativeWidth × nativeHeight` and at 3840×2160. From zoom ≈ 1.5 on the Duo the
   stream is the Mac's native 3024×1964 and pinching in shows real detail. The request goes out 400 ms after the
   pinch ends; until the new epoch arrives the old picture is simply magnified.

```swift
// RDInput, pure
public enum VideoSizePolicy {
    public static let zoomSteps: [CGFloat] = [1, 1.5, 2]
    /// The box to put in StartVideo, long side first, even numbers.
    public static func box(viewSize: CGSize, screenScale: CGFloat, zoom: CGFloat,
                           native: (width: Int, height: Int)?, cap: (width: Int, height: Int) = (3840, 2160))
        -> (maxWidth: Int, maxHeight: Int)
}
```

The agent needs only two additions: it fills the four new `VideoConfig` fields from `CGDisplayCopyDisplayMode`
(`pixelWidth`/`pixelHeight`, `width`/`height`; already used in `fit`), and it applies the 30 fps cap above
5 megapixels. The rate controller's `scale` multiplies whatever box the client asked for.

Not done in M4: cropping the capture to the zoomed region (`sourceRect` **[V: header]**). It would cut bitrate at
high zoom, but every pan would wait for a round trip. Revisit if native-size streaming proves too heavy on 5G.

## 7. Pinch-zoom

```swift
// RDInput, pure
public struct ViewportController: Sendable, Equatable {
    public private(set) var mapping: ViewportMapping
    public var maxZoom: CGFloat = 4
    public init()
    public mutating func setSizes(video: CGSize, view: CGSize)          // keeps zoom and the centre's meaning
    public mutating func pinch(scale: CGFloat, anchor: CGPoint, translation: CGSize)   // incremental; anchor in view points
    public mutating func endGesture()                                   // zoom < 1.08 snaps to 1 and re-centres
    public mutating func follow(x: Double, y: Double, margin: CGFloat = 44)   // pan just enough to keep the point inside
    public mutating func reset()
    public var isZoomed: Bool { get }
}

public enum TrackpadOutput { …existing…; case pinch(scale: CGFloat, anchor: CGPoint, translation: CGSize); case pinchEnded }
```

- **Clamping:** zoom in `1…maxZoom`; the picture always covers the view along any axis where it is larger than
  the view (no empty band dragged in), and stays centred along an axis where it is smaller.
- **Recognising a pinch** (both interpreters, raw touches as in M2 §4.2): a two-finger gesture is undecided until
  the fingers have moved 10 pt. If the distance between them changed by more than 8 % and by more than the
  centroid moved, it is a **pinch** for the rest of the gesture; otherwise it is a **scroll**, exactly as today.
  A two-finger tap is still a right-click. A pinch never sends anything to the Mac.
- **Trackpad mode:** the pinch anchors on the **cursor** (the thing being looked at), and afterwards
  `follow(cursor)` runs every display frame, so the view pans as the pointer nears an edge (PLAN §2.4).
- **Direct-touch mode:** the pinch anchors on the fingers' centroid and its translation pans (as in Maps). Taps
  already map through `ViewportMapping`, so they land correctly at any zoom **[V: `ViewportMappingTests`
  cover zoom/center]**.
- The toolbar gets a **Fit** button while zoomed. `SessionModel.viewport` becomes `controller.mapping`.

## 8. Fast reconnect

Where the time goes today (to be measured in step 2, the numbers below are estimates **[A]**): QUIC + TLS 1.3
with a Secure Enclave signature, one round trip; `hello` → `helloAck`, one; `startVideo`, then `whois`
(20–30 ms, cached), `SCShareableContent` and `startCapture` (hundreds of ms), then a keyframe of 200+ KiB.

| # | Piece | Side | Helps M3 build |
|---|---|---|---|
| 1 | **Takeover.** A new admitted connection whose pinned fingerprint equals the current viewer's replaces it: the old session gets `stop(reason: Bye.replaced)` and the new one is served. Another device still gets `busy`. Today a phone whose connection died uncleanly (tunnel, lift, dead zone) is refused as `busy` until the old connection's 30 s idle timeout. | Mac app | **yes** |
| 2 | **Warm capture.** `ScreenVideoSource` becomes one long-lived object. `stop()` pauses it and arms a 20 s timer instead of tearing down; a `start` for the same display, size, codec and cursor mode inside that window reuses the `SCStream` and encoder and immediately encodes the retained last frame as a keyframe. The display-wake assertion is held through the window. The Screen Recording indicator therefore stays on for up to 20 s after a disconnect (§11 Q5). Revoke and Disconnect All tear down at once. | Mac app | **yes** |
| 3 | **Pipelined `hello` + `startVideo`** (§2.3). | package, client side | no |
| 4 | **`stopVideo` on background.** The app sends `stopVideo`, keeps the connection under a `beginBackgroundTask` **[V]** for up to 20 s, and on return sends `startVideo`: one round trip to a picture. If iOS suspended it longer, the connection is gone and piece 5 runs. | package + iOS | no |
| 5 | **Automatic reconnect.** On `connectionLost`, `timedOut` or `connectFailed` in the foreground the app reconnects by itself, keeping the last frame on screen under a "Reconnecting…" badge. | package (`ReconnectPolicy`) + iOS | no |
| 6 | **Timeline.** Both sides record connect → established → first frame, shown in the overlay and logged by the agent, so each piece has a number. | package | agent side yes |

```swift
// RDSession, pure
public struct ReconnectPolicy: Sendable {
    public enum Decision: Sendable, Equatable { case retry(after: Duration), giveUp }
    public init(delays: [Duration] = [.zero, .milliseconds(300), .seconds(1), .seconds(2), .seconds(4)],
                window: Duration = .seconds(90))
    /// `.giveUp` at once for notPaired, agentIdentityMismatch, stopped, and rejected(unauthorized / versionMismatch);
    /// `busy` retries every 4 s; everything else walks `delays`, repeating the last, until `window` has passed.
    public mutating func next(after reason: SessionEndReason, elapsed: Duration) -> Decision
    public mutating func succeeded()
}

public struct ConnectTimeline: Sendable, Equatable {       // milliseconds from run(); nil until reached
    public var connectedMs: Double?, establishedMs: Double?, configuredMs: Double?, firstFrameMs: Double?
}
extension ClientSession {
    public var timeline: ConnectTimeline { get }
    public func stopVideo() async                           // no-op unless the agent lists "stopVideo"
    public func setNetwork(_ network: String?, constrained: Bool) async
}
```

Not used: TLS session resumption and 0-RTT. `Network.QUIC` exposes identity, validator, peer authentication and
cipher suites only; `earlyDataEnabled` exists on `TLS` and `DTLS`, not on `QUIC` **[V: swiftinterface]**.
Connection migration needs nothing from us: the QUIC path runs inside the Tailscale tunnel, whose addresses do
not change when the phone moves between Wi-Fi and cellular (observed in M1 §12 **[V, device]**). For the same
reason the connection's own `NWPath` cannot say "cellular"; the app reads the system path with `NWPathMonitor`
(`isExpensive`, `isConstrained`, `usesInterfaceType(.cellular)` **[V]**; that a split-tunnel VPN leaves the
default path as the physical interface is **[A]**).

Targets: resume from a short background ≤ 300 ms on Wi-Fi; a full reconnect ≤ 700 ms on Wi-Fi and ≤ 1.2 s on 5G.

**Display wake** (`DisplayWake.swift`, already in): the agent wakes the display at admission and holds it; with
warm capture the hold extends through the 20 s window. A display that needs the full 3 s to wake delays the
first frame by that much; the client shows the existing "starting video" state. Lid closed with no external
display is still "display not found" and is not solved here.

## 9. Stats, apps, and what the installed phone gets

### 9.1 Mac agent

- Menu: one line while a viewer is connected, from `AgentSession.agentStats`:
  `HEVC 2034×1326 · 60 fps · 3.1 / 6.0 Mbit/s · direct · steady`, plus the existing client line.
- `-rd.rateLog YES`: appends one CSV row per second (time, target, sent, fps, refused, send delay, client
  latency, RTT, state, reason) to `rate.csv` next to `selftest.log`, capped at 1 MiB. Numbers only. This is how
  a session the owner runs from 5G gets analysed afterwards.
- Path poll: at admission and every 10 s, `TailscaleCLI.path(of:)` → `session.setPath`.
- Loopback viewer: codec picker, link preset (`ThrottledTransport`), local cursor on/off, the full stats block.
  `LoopbackSelfTest` gains scenarios: each codec for 5 s (fps, bitrate, latency, connect → first frame), a
  throttle step (time to converge, frames refused), takeover, and warm restart.

```swift
// RDSecurity
public struct TailscalePath: Sendable, Equatable { public var isDirect: Bool; public var relayRegion: String? }
extension TailscaleJSON { public static func parsePath(_ status: Data, peerAddress: String) throws(TailscaleJSONError) -> TailscalePath? }
extension TailscaleCLI { public func path(of address: String) async -> TailscalePath? }    // uncached status call
```

### 9.2 iOS app

- `SessionModel`: `ViewportController`, reconnect loop with `ReconnectPolicy`, `NWPathMonitor` → `setNetwork`,
  re-request of the video box (§6), `agentStats`, `timeline`, settings (codec Auto / H.264 only; cellular data
  ceiling; show stats).
- `RemoteScreenView`: video layer framed to `pictureRect`; cursor layer; pinch outputs applied to the controller.
- Stats overlay, two sizes. Compact: `HEVC · 60 fps · 3.1 Mbit/s · 38 ms · direct`. Detailed adds resolution and
  scale step, target vs. sent bitrate, RTT, frames dropped / refused, network kind, rate state and reason, and
  the connect timeline. It keeps clear of the camera region as PLAN §2.5 asks.

### 9.3 What the **current M3 iPhone build** gets, with no update

| After step | Effect on the installed phone |
|---|---|
| 6 | Adaptive bitrate, frame rate and resolution steps on H.264, on Wi-Fi and 5G. The M3 overlay keeps showing its own latency and the (new) resolution; the agent's menu and `rate.csv` show the rest. |
| 8 | A relayed (DERP) path starts low instead of stalling at 11 Mbit/s. |
| 9 | No more `busy` after an unclean drop; reconnect works immediately. |
| 10 | Reopening the app within 20 s shows the picture sooner (capture is still warm). |
| — | HEVC, local cursor, zoom, auto-reconnect and the new overlay all need the M4 build. |

## 10. Testing

### 10.1 `swift test` (no phone, no apps)

| Area | Tests |
|---|---|
| Control messages | Round trip of the new messages and fields; **M3 compatibility both ways** with frozen M3 structs and golden JSON (M3 decodes M4 JSON; M4 decodes M3 JSON; unknown types → `.unknown`); `negotiateCodec` table. |
| Handshakes | Pipelined start against the agent state machine, including a refused hello; `stopVideo` → `ready` → `startVideo`; `stopVideo` before hello is a protocol error. |
| Frame header | Codec bits round trip; an M3-encoded header decodes as H.264. |
| `InputCodec` | `cursorShape` round trip, exact bytes, oversize rejected, truncated throws; report with and without `shapeID`; fuzz. |
| `VideoEncoder` (skipped without a hardware encoder) | Both codecs: first frame is a keyframe with 2 / 3 parameter sets; forced keyframe; `setBitrate` lowers the output rate within 1 s on noise content; **encode → `EncodedFrame` → wire → `SampleBufferFactory` → `VTDecompressionSession`** decodes every frame; a codec switch mid-stream rebuilds the format. |
| `RateController` | Scripted samples with a fake clock: ramp-up to the ceiling; one overuse → 0.75 × delivered; hold-off timers; no growth while application-limited; fps step and hysteresis; scale steps only at the floor; `setLimits` clamps at once; never outside `[min, max]`. |
| Sessions over `InMemoryTransport` | Throttled link: target converges below the link rate and recovers; `setRate` and scaled `start` reach the fake source; `agentStats` only to a client that asks; codec and cursor mode rewritten per negotiation; shapes sent once and before their report; an M3-shaped client gets none of it. |
| `CursorPredictor` | Report + unacknowledged moves; acknowledgement removes them; clamping at edges; absolute move wins; stale report fallback. |
| `ViewportController`, `VideoSizePolicy` | Anchor stays under the fingers; clamp rules; snap to fit; `follow` moves minimally; size changes keep the centre; box quantisation and caps. |
| Interpreters | Pinch vs. scroll vs. two-finger tap from recorded touch sequences; a pinch emits no `InputEvent`. |
| `ReconnectPolicy`, `ThrottledTransport`, `TailscaleJSON.parsePath` | Decision table; pacing within 10 %; direct, relayed, missing peer, garbage (fixtures with made-up names). |
| QUIC loopback | HEVC frames end to end; `report()` returns plausible numbers or `nil` (this is where the `dataTransferReport` assumption is settled). |

### 10.2 Mac only: loopback viewer and self-tests

HEVC on screen in `AVSampleBufferDisplayLayer` (macOS); rate control against the link presets with real capture
and encoder; `showsCursor = false` and the drawn pointer with real shapes (I-beam, resize, hidden); native-size
streams at 30 / 60 fps; takeover and warm restart timings; `rate.csv` contents. The iOS Simulator against the
local agent (`-rd.allowLocalPeers YES`, paste pairing, as M3 §8.2) exercises all of half B's code except touch
feel and hardware decode.

### 10.3 Needs the phone

| Check | Build |
|---|---|
| Rate control on real Wi-Fi and 5G; a forced DERP path; the walk from Wi-Fi to cellular. | **M3 build**, then M4 |
| Takeover after airplane-mode toggling; warm restart feel. | **M3 build** |
| HEVC hardware decode and its latency vs. H.264; text sharpness. | M4 |
| Pointer feel (prediction, no rubber-banding), shapes, pointer size. | M4 |
| Pinch vs. scroll discrimination, follow-the-cursor panning, detail after zoom. | M4 |
| Background → foreground inside and beyond 20 s; auto-reconnect in a lift. | M4 |
| Low Data Mode and the cellular ceiling; overlay placement on the Duo's outer and inner displays. | M4 |

## 11. Open questions for the owner

Recommendation first in each.

1. **May the agent be updated and relaunched while you are away?** (a) **Yes, with the guarded procedure of §13
   R1** (self-test, automatic rollback to the M3 build, never during a session) — recommended, it is the only way
   half A reaches you now; (b) land half A in git only and deploy when you are back.
2. **Cursor shape from the deprecated `NSCursor.currentSystem`?** (a) **Yes, with the arrow fallback**: it works
   today, and nothing supported replaces it — recommended; (b) arrow only (no I-beam or resize shapes);
   (c) keep the cursor in the video (no local pointer; it then lags with the picture).
3. **Data use on cellular.** (a) **Ceiling of 8 Mbit/s on cellular (about 3.6 GB per hour at worst, far less on a
   still screen), 1.5 Mbit/s in Low Data Mode, with a setting** — recommended; (b) no ceiling, quality first;
   (c) a hard low default (3 Mbit/s).
4. **Default codec.** (a) **HEVC whenever both sides can, with an "H.264 only" switch** — recommended (about a
   third fewer bits for the same text in the spike); (b) H.264 by default until HEVC has been compared on the
   phone.
5. **Warm capture after disconnect.** (a) **20 s, during which the Screen Recording indicator stays on** —
   recommended; (b) 5 s; (c) off (every reconnect pays the full capture start).
6. **Delivering half B.** (a) **Pull the TestFlight setup forward from M11 as its own small task, in parallel
   with half A** — recommended, nothing else blocks the iOS steps; (b) wait until you are back at the Mac and
   install from Xcode.
7. **Change the Mac's display mode for a session** (a "larger text" mode so the desktop is readable unzoomed)?
   (a) **Not in M4**: pinch-zoom with follow-the-cursor first, decide after using it — recommended; (b) add a
   toolbar option now.

### Owner answers (2026-12-03)

All seven went with the recommendation.

| # | Answer |
|---|---|
| 1 | (a) Update and relaunch the agent remotely, using the guarded procedure (self-test, automatic rollback to M3, never mid-session). `scripts/deploy-agent.sh` comes before the first deploy. |
| 2 | (a) `NSCursor.currentSystem`, with the arrow fallback. |
| 3 | (a) 8 Mbit/s on cellular, 1.5 Mbit/s in Low Data Mode, with a setting. |
| 4 | (a) HEVC when both sides can, with an "H.264 only" switch. |
| 5 | (a) 20 s warm capture. |
| 6 | (a) TestFlight setup pulled forward from M11 as its own task, in parallel with half A. Signing and App Store Connect changes go to the owner first. |
| 7 | (a) Not in M4. |

## 12. What was verified, and how

**Read in the Xcode 27.2 SDK headers / swiftinterfaces:** `kVTVideoEncoderSpecification_EnableLowLatencyRateControl`
(its text lists H.264-style behaviours only; HEVC support was settled by running);
`kVTCompressionPropertyKey_AverageBitRate`, `_DataRateLimits`, `_MaxAllowedFrameQP`, `_MinAllowedFrameQP`,
`_EnableLTR`, `_MaximumRealTimeFrameRate`; `kVTProfileLevel_HEVC_Main_AutoLevel` (no 4:4:4 constant);
`CMVideoFormatDescriptionCreateFromHEVCParameterSets`, `…GetHEVCParameterSetAtIndex` (macOS, iOS);
`VTIsHardwareDecodeSupported` (iOS 11+); `SCStreamConfiguration.showsCursor`, `showMouseClicks`, `sourceRect`,
`SCStream.updateConfiguration`, and the absence of any cursor image API in ScreenCaptureKit;
`NSCursor.currentSystemCursor` deprecation text; `NetworkConnection.dataTransferReport()`,
`establishmentReport()`, `currentPath`, `onViabilityUpdate`, `onBetterPathUpdate`;
`DataTransferReport.PathReport` (`transportSmoothedRTT`, `retransmittedTransportByteCount`, …);
`NWPath.isExpensive`, `isConstrained`, `linkQuality`; `Network.QUIC` options (no resumption or early data);
`UIScreen.nativeScale`, `UIApplication.beginBackgroundTask(withName:)`, `backgroundTimeRemaining`;
`AVSampleBufferDisplayLayer.isReadyForDisplay`.

**Run on this Mac (M5 Pro, macOS 27.2), throwaway command-line spikes:**

| Spike | Result |
|---|---|
| Low-latency `VTCompressionSession` for H.264 and HEVC at 2034×1326, 3024×1964, 3456×2234; 240 synthetic frames | Both create (`…h264.rtvc`, `…hevc.rtvc`); encode times and keyframe sizes as quoted in §3.1; one IDR then only forced ones. |
| Live `AverageBitRate` changes 8 → 2 → 12 → 1 Mbit/s on noise content | Output follows within 30 frames on both codecs. |
| `DataRateLimits`, `MaxAllowedFrameQP`, `MinAllowedFrameQP`, `EnableLTR`, `MaxFrameDelayCount`, `SpatialAdaptiveQPLevel`, `PrioritizeEncodingSpeedOverQuality` on the low-latency encoders | Accepted / `-12900` as listed in §3.1. |
| HEVC parameter sets out, format description rebuilt from raw sets, all frames decoded with `VTDecompressionSession` | 3 sets (VPS, SPS, PPS); 240 of 240 decoded. |
| `NSCursor.currentSystem` from a background command-line process | Non-nil, hot spot, four representations, < 1 ms. |
| `tailscale status --json` | Peer entries have `CurAddr` (empty when relayed), `Relay`, `PeerRelay`. |

**Assumed, with the step that settles it:** HEVC decode on the Duo and its latency (14); the M3 client following
agent-initiated resolution changes on the device (6); `dataTransferReport()` on QUIC, repeatedly (5);
`DataRateLimits` having a useful effect (3); `currentSystem` tracking other apps' cursors (11); DERP throughput
and the 3 Mbit/s relay ceiling (8); `NWPathMonitor` reporting the physical interface under Tailscale (16);
background-task time being enough for a 20 s hold (16); TCC and Keychain grants surviving an agent replacement
at the same path and signature (R1).

## 13. Risks

| # | Risk | Mitigation |
|---|---|---|
| **R1** | **An agent update locks the owner out** while away: the new build fails to start, loses Screen Recording or Accessibility (TCC is tied to the signature and path), or cannot read its Keychain identity. | Deploy only when no viewer is connected. Keep the running M3 bundle as `MacAgent-previous.app`. Replace in place (same path, bundle ID, team). Then run `-rd.selfTest` (loopback video), check `CGPreflightScreenCaptureAccess()` and the listener state; on any failure, or if the agent is not listening 30 s after launch, put the previous bundle back and relaunch it. The procedure is a script the main session runs; step 6 is the first to need it. Blocked on Q1. |
| R2 | The rate controller oscillates or starves quality on a good link. | Pure and unit-tested; constants are data; `rate.csv` from real sessions; `RateControlPolicy.fixed` is one launch argument away (`-rd.rateControl fixed`). |
| R3 | Agent-initiated resolution steps confuse the M3 client on the device. | `allowsScaleSteps` is off for clients without `"agentStats"` until go/no-go A (step 6) has shown it working. |
| R4 | HEVC decode on the phone is slower or less robust than H.264. | Per-session fallback: the "H.264 only" switch; and a `decodeError` keyframe request storm (3 in 5 s) makes the client re-request with `codec: "h264"`. |
| R5 | `NSCursor.currentSystem` starts returning `nil`. | Arrow fallback is built in; the mode can be switched to cursor-in-video per session (`StartVideo.cursor`). |
| R6 | Pinch misread as scroll, or the reverse. | Thresholds are `TrackpadConfiguration` values; recorded touch sequences from the device become tests. |
| R7 | Native-size streams are too heavy for 5G. | The zoom request is capped by the rate controller's `scale`; on cellular the box never exceeds zoom step 1.5 unless the link holds its target. |
| R8 | Warm capture keeps encoding or keeps the display awake too long. | Paused capture encodes nothing; one timer releases stream, encoder and wake assertion; covered by the self-test. |

## 14. Implementation steps

Paths are relative to `tools/remote-desktop/`. `Kit/` = `Packages/RemoteDesktopKit/`, `Agent/` =
`Apps/MacAgent/MacAgent/`, `iOS/` = `Apps/iOS/RemoteDesktop/`. Both Xcode projects use synchronized folders, so
new source files need no project edits. Each step leaves `swift test` green, both apps building, **and the
installed M3 phone working against the new agent**.

**Split:** [package] steps are the architect's; [mac-app] and [ios-app] steps are the app engineer's. §2–§8 are
the API contract. After **step 1** the wire types exist, so iOS work (steps 14–18) can be written in parallel
with half A against the signatures above; it is merged in order and tested on the Simulator until Q6 is settled.

**Project file edits: none.** No package product is added and no entitlement or Info.plist key is needed
(`beginBackgroundTask` needs no background mode). If Q6 = (a), the TestFlight task has its own signing and
archive changes; they are not part of these steps.

### Half A — package and Mac agent (no phone update needed)

| # | Tag | Step | Files |
|---|---|---|---|
| 1 | [package] | All wire types of §2: feature constants, `negotiateCodec`, `StopVideo`, `AgentStats`, the optional fields, `Bye.replaced`, `CursorShape` + codec, `CursorReport.shapeID`, `VideoCodec.hevc`, `EncodedFrame.codec`, header codec bits. Handshake changes (pipelined start, `stopVideo`). M3 compatibility tests. No behaviour change yet: nothing sends the new things. | `Kit/Sources/RDProtocol/ControlMessage.swift`, `Handshake.swift`, `InputEvent.swift`, `InputCodec.swift`; `Kit/Sources/RDMedia/EncodedFrame.swift`, `VideoFrameHeader.swift`; tests |
| 2 | [package] | Measurement first: `FrameGate.Counters`; send-delay and byte accounting in `AgentSession`; `AgentSession.agentStats` (local stream, fixed rate); `ConnectTimeline` on both sessions. | `Kit/Sources/RDMedia/FrameGate.swift`; `Kit/Sources/RDSession/AgentSession.swift`, `ClientSession.swift`, `ConnectTimeline.swift`; tests |
| 3 | [package] | `VideoEncoder` (both codecs, `setBitrate`, `setFrameRate`, `isSupported(_:)`), `H264Encoder` typealias; HEVC parameter sets in `EncodedFrame(encoderOutput:)`; codec-agnostic `SampleBufferFactory` and `VideoDisplaySink`; encode → decode tests. | `Kit/Sources/RDMedia/VideoEncoder.swift` (replaces `H264Encoder.swift`), `SampleBufferFactory.swift`, `VideoDisplaySink.swift`; tests |
| 4 | [package] | `RateController` with its tests. Pure; nothing calls it yet. | `Kit/Sources/RDMedia/RateController.swift`; `Kit/Tests/RDMediaTests/RateControllerTests.swift` |
| 5 | [package] | Rate control in the session: `VideoSource.setRate`, `RateControlPolicy`, the 250 ms loop, scale steps through `start`, request rewriting (codec, cursor mode), `agentStats` on the wire, `setPath`, `TransportReport` (+ the QUIC implementation, settling the `dataTransferReport` assumption). `InMemoryTransport` throttle; `ThrottledTransport`. | `Kit/Sources/RDSession/AgentSession.swift`, `VideoSource.swift`; `Kit/Sources/RDTransport/Transport.swift`, `QUICTransport.swift`, `InMemoryTransport.swift`, `ThrottledTransport.swift`; tests |
| 6 | [mac-app] | **Go/no-go A.** `ScreenVideoSource` on `VideoEncoder`: codec from the request (HEVC creation failure → H.264), `setRate` (encoder + `SCStream.updateConfiguration` for the frame interval **[A]**), the four `VideoConfig` fields, 30 fps above 5 MP. `AgentController`: `.adaptive`, stats line in the menu, `-rd.rateLog`, `-rd.rateControl fixed`. Loopback viewer: codec and link pickers, stats; self-test scenarios. The R1 deploy script. **Check with the M3 phone on Wi-Fi and 5G:** picture adapts, no stalls, `rate.csv` sane; resolution steps follow (else keep R3's switch off). | `Agent/ScreenVideoSource.swift`, `AgentController.swift`, `AgentModel.swift`, `MacAgentApp.swift`, `LoopbackViewer.swift`, `LoopbackPair.swift`; `scripts/deploy-agent.sh` |
| 7 | [package] | `TailscalePath`, `TailscaleJSON.parsePath`, `TailscaleCLI.path(of:)`. | `Kit/Sources/RDSecurity/TailscaleWhois.swift`, `TailscaleCLI.swift`; `Kit/Tests/RDSecurityTests/TailscaleJSONTests.swift` + fixture |
| 8 | [mac-app] | Path poll → `setPath` and the relay ceiling; remembered start bitrate per device and path. Check with the M3 phone on a forced relay if one can be arranged. | `Agent/AgentController.swift` |
| 9 | [mac-app] | Takeover by the same device (§8 piece 1); the connection log gains a "replaced" event value. Self-test scenario with two loopback viewers on one identity. | `Agent/AgentController.swift`, `LoopbackViewer.swift`; `Kit/Sources/RDSession/ConnectionLog.swift` |
| 10 | [mac-app] | Warm capture (§8 piece 2): one long-lived `ScreenVideoSource`, pause on `stop`, 20 s timer (Q5), reuse on a matching `start`, immediate teardown on revoke / Disconnect All / Listening off; wake assertion held through the window. Timings in the self-test. | `Agent/ScreenVideoSource.swift`, `AgentController.swift`, `DisplayWake.swift` |
| 11 | [package] | Cursor, agent half and client half: `CursorImage`, `CursorShapeSource`, ID table and 30 Hz reports in `InputReceiver`, `"cursor"` advertised when a source exists; `CursorPredictor`; `ClientSession.cursor`, `cursorShape(_:)`, `isCursorLocal`, 72 KiB read limit. | `Kit/Sources/RDSession/InputReceiver.swift`, `AgentSession.swift`, `ClientSession.swift`, `CursorShapeSource.swift`; `Kit/Sources/RDInput/CursorPredictor.swift`, `InputOutbox.swift`; tests |
| 12 | [mac-app] | `SystemCursorShapeSource` (Q2); `showsCursor` from the request; loopback viewer draws the predicted pointer with real shapes. Settles whether `currentSystem` tracks other apps' cursors. | `Agent/SystemCursorShapeSource.swift`, `ScreenVideoSource.swift`, `AgentController.swift`, `LoopbackViewer.swift` |
| 13 | [package] | Client-side pure pieces for half B: `ViewportController`, `VideoSizePolicy`, pinch outputs in `TrackpadInterpreter` and `DirectTouchInterpreter`, `ReconnectPolicy`, `ClientSession.stopVideo` / `setNetwork` / `agentStats` stream, agent handling of `stopVideo` and of `ClientStats.network` / `constrained` / `StartVideo.maxBitrate` in the limits. | `Kit/Sources/RDInput/ViewportController.swift`, `VideoSizePolicy.swift`, `TrackpadInterpreter.swift`, `DirectTouchInterpreter.swift`; `Kit/Sources/RDSession/ReconnectPolicy.swift`, `ClientSession.swift`, `AgentSession.swift`; tests |

### Half B — iOS app (Simulator now; device once a build can be delivered)

| # | Tag | Step | Files |
|---|---|---|---|
| 14 | [ios-app] | HEVC and stats: `videoCodecs: ["hevc", "h264"]`, `StartVideo.codec`, `"agentStats"`; codec setting (Q4); overlay v2 (compact / detailed, timeline); decode-error fallback to H.264 (R4). | `iOS/SessionModel.swift`, `SessionView.swift`, `StatsOverlay.swift` (new) |
| 15 | [ios-app] | Scaling: request the view's pixel box with a 400 ms debounce; pixel-aligned video layer framed to `pictureRect`. | `iOS/SessionModel.swift`, `VideoDisplayView.swift`, `RemoteScreenView.swift` |
| 16 | [ios-app] | Reconnect: `ReconnectPolicy` loop, last frame kept under a badge, `stopVideo` + background task on background, `startVideo` or reconnect on return; `NWPathMonitor` → `setNetwork`; cellular ceiling setting (Q3) → `StartVideo.maxBitrate`. | `iOS/SessionModel.swift`, `SessionView.swift`, `NetworkKind.swift` (new) |
| 17 | [ios-app] | Pinch-zoom: `ViewportController` in `SessionModel`; pinch outputs from both touch views; follow-the-cursor in trackpad mode; **Fit** button; zoom-step re-request (§6 item 3). | `iOS/SessionModel.swift`, `RemoteScreenView.swift`, `Input/RemoteTrackpadView.swift`, `Input/DirectTouchView.swift`, `SessionView.swift` |
| 18 | [ios-app] | Local cursor: `"cursor"` feature, `StartVideo.cursor = "local"`, `CursorLayerView` on a `CADisplayLink`, shape cache → `CGImage`, built-in arrow, minimum size. | `iOS/CursorLayerView.swift` (new), `RemoteScreenView.swift`, `SessionModel.swift`, `Assets.xcassets` (arrow) |
| 19 | [ios-app] [mac-app] | **Device acceptance** (§10.3) on the iPhone Duo and an iPad; tune the constants from `rate.csv` and recorded touches; then docs: PLAN decisions log, README, and §15 below. | `docs/PLAN.md`, `README.md`, `docs/M4-DESIGN.md` |

## 15. Implementation notes and deviations

*(Filled in as steps land, as in M1 §11, M2 §11 and M3 §13.)*

**Step 1 (wire types, handshakes).**

- `ClientHandshake.start(hello:request:pipelined:)` has a `pipelined` argument (default `true`); that is what
  `ClientSession.Configuration.pipelineStart` passes. A request changed before the ack is sent again on the ack.
- `ClientHandshake.stopVideo()` does nothing unless the agent's ack lists `"stopVideo"`, so the rule lives in the
  state machine and not only in the session. After a stop, a `videoConfig` that was already on its way is
  ignored in `ready`; without a stop it is still a protocol error.
- The **agent half of `stopVideo` landed here, not in step 13**: `AgentHandshake` returns `.stopVideo`, so
  `AgentSession` has to act on it. It stops the source (after a start that is in flight has returned), and
  always advertises `"stopVideo"`. `ClientSession.stopVideo()` exists too. No M3 peer sends or sees any of it.
- `cursorShape` (`0x82`) keeps the input stream's common prefix: `type u8, seq u32` (unused, 0), then the body
  of §2.4. `InputCodec.encode(_: CursorShape)` throws `InputCodecError.malformed` for ID 0, an empty or
  oversize PNG, or a size that does not fit its field. The 72 KiB agent → client limit is
  `InputCodec.maxAgentPayloadSize`.
- Reserved codec values (2, 3) in the frame header fail `VideoFrameCoding.decode` with
  `VideoFrameError.unsupportedCodec`; the client then treats the frame as missing, like any malformed frame.
- `StartVideo.cursorInVideo` / `.cursorLocal` name the two `cursor` values.
- The HEVC branches of `SampleBufferFactory.makeFormatDescription` and `EncodedFrame(encoderOutput:codec:)`
  came with `VideoCodec.hevc` (the switches must be exhaustive); step 3 adds the encoder and the tests.

**Step 2 (measurement).**

- `FrameGate.leave(abandoned: Bool = false)` is one method with a default, so `leave()` keeps compiling. The
  Mac source must pass `true` where the encoder dropped or failed a frame (step 6); until then
  `framesDroppedByEncoder` stays 0.
- Send delay is measured exactly as §4.1 says. `AgentSession.sendFrames` reads the source's frames on a small
  pump task that stamps each one as it leaves the encoder, so a frame that queued behind a slow send is not
  taken for a fresh one. A send that has not returned yet counts with its age (`VideoMeter`, internal).
- `AgentSession.Configuration.statsInterval` (1 s) sets the `agentStats` rate. Until step 5 the stats say
  `state: "fixed"`, `scale: 1`, `path: unknown` and the target from the `VideoConfig`.
- `ConnectTimeline` is a property on both sessions (`timeline`, actor-isolated). Each point is recorded once
  per session; the agent's `connectedMs` is 0 by definition (its session starts with an accepted connection).
  A resume after `stopVideo` is not timed separately yet.

**Step 3 (`VideoEncoder`).**

- **`DataRateLimits` is not set** (settles §3.1 **[A]**). Both low-latency encoders accept the property and
  ignore it: with and without it the output of a 150-frame run was byte for byte the same, on content that
  fits the budget and on content whose first second ran at 17–23 Mbit/s against a 4 Mbit/s target.
  `AverageBitRate` alone steers the encoder.
- `setBitrate` measured in the tests (640×480, 30 fps, 4-bit luma noise): 4 Mbit/s → 500 kbit/s shows in the
  very next second (about 0.4 Mbit/s) on both codecs, with no keyframe. Full-range noise is useless as test
  content: the first keyframe alone is 390–610 KiB and the encoder then drops most frames.
- `VideoEncoder.isSupported(_:)` replaces the static property `isSupported` (a property and a method cannot share
  the name). `Configuration.defaultBitrate` takes the codec. Neither old spelling was used by the apps.
- `SampleBufferFactory.init()` and `VideoDisplaySink.init(layer:)` lost the `codec` argument outright; no app
  passed it. Both expose `codec` (optional, known after the first keyframe). A delta frame of another codec
  than the current format throws `missingFormatDescription`, so the sink asks for a keyframe.
- `H264Encoder` is a deprecated typealias: the Mac app builds with two deprecation warnings until step 6.

**Step 4 (`RateController`).**

- `init(limits:tuning:)`, not `init(limits:frameInterval:)`. The frame interval follows the controller's own
  `rate.fps`, and the frame-rate rule needs the picture size, so **`Limits` has `pixelCount`** (pixels of the
  stream at scale 1). A changed `pixelCount` in `setLimits` means a new stream: scale 1, keyframe grace.
- The constants are `RateController.Tuning` (a public struct, `controller.tuning`).
- **Keyframe grace**, not in §4.2: nothing is judged for 2 s after a keyframe is expected (stream start, a
  resolution step, `keyframeExpected(at:)` for one the client asked for). A keyframe is 200+ KiB (§3.1) and on a
  slow link looks exactly like overuse.
- **A cut uses `max(delivered, 0.5 × target)`** as what the link carried. With plain `delivered`, the first busy
  interval after a still screen (almost nothing sent in the last second) would throw the bitrate to the floor
  whatever the link can do. One cut therefore never goes below 0.375 × the target; a link that really collapsed
  gets there in the next cut, 1.5 s later.
- "Overuse for 5 s" at the floor means: overuse intervals with gaps of at most 2 s, spanning 5 s.
- An encoder that reports dropped frames counts as using its budget (for the 70 % rule).
- The start frame rate is the full rate unless the start bitrate is under the 0.012 bit/px mark. "Relay and Low
  Data Mode start at 30" is therefore the session's job: it passes `maxFps: 30` for those (steps 8 and 13).
- `Sample.rttMs` is carried for the log; no rule uses it. `State.floor` wins over `backoff`.

**Step 5 (rate control in the session, `ThrottledTransport`).**

- **`dataTransferReport` (settles §4.1 [A]):** `NetworkConnection.dataTransferReport()` works on a QUIC
  connection, answers in under 1 ms and can be asked again and again. It covers a zero-length interval, so
  every byte and packet counter is 0: **only the smoothed RTT is live** (whole milliseconds; 0 on loopback,
  reported as `nil`). There is no retransmit share: `retransmitPercent` stays absent, and the controller runs
  on the agent's own signals as §4.2 planned. `Transport` gained `report() async -> TransportReport?`
  (default `nil`); the session asks at the stats rate. `AgentSession.setTransportReport(rttMs:retransmitFraction:)`
  exists for a transport that cannot answer.
- `RateControlPolicy` is a struct: `.fixed`, `.adaptive(maxBitrate:minBitrate:startBitrate:)`, plus the
  ceilings (`relayMaxBitrate` 3 Mbit/s, `cellularMaxBitrate` 8, `constrainedMaxBitrate` 1.5), `interval`,
  `tuning` and `scaleStepsForLegacyClients` (false: an M3 viewer never gets a resolution step, R3).
- The session negotiates the request before the source sees it: `codec` is the agreed one, `cursor` is `nil`
  unless both sides list `"cursor"`, the box is already scaled, and under `.adaptive` **`maxBitrate` is the
  start bitrate** the source must open its encoder with. The session then writes the controller's bitrate and
  fps into the `VideoConfig` it sends. Later changes reach the source through
  `VideoSource.setRate(bitrate:fps:)` (default: no-op); a resolution step is a restart with a smaller box.
- **The agent strips `"cursor"` from its advertised features until step 11**, whatever the app passes, so no
  viewer hides a cursor the agent does not report yet.
- Corrects the step 4 note: a changed `pixelCount` (the viewer's box changed) **keeps the scale**; it only
  gives keyframe grace and restarts the timers.
- Landed early, from step 13: the agent acts on `ClientStats.network` / `constrained` and
  `StartVideo.maxBitrate`; `ClientSession.agentStats` delivers the agent's stats. Relay and Low Data Mode cap
  the frame rate at 30, as does a picture over 5 MP.
- `AgentStats.reason` (optional string) says why the last change happened. `AgentSession.setPath` is `async`;
  `AgentSession.videoRate` shows the current rate.
- `ThrottledTransport` shapes **only the sends of the side it wraps**: the agent listens through it. One
  delivery queue per connection keeps the link first in, first out; with a queue per stream, jitter put video
  frames (one stream each) out of order and the viewer dropped them. Datagrams pass unshaped.
  `InMemoryTransport.Options.bytesPerSecond` / `latency` wrap both ends in it.
- A `stopVideo` that crossed a newer `startVideo` no longer stops the new stream (a stale flag in the start loop).
- The constants are untuned: tuning needs the Mac app's source (step 6) and real links.

**Step 6 (Mac app).**
- `ScreenVideoSource` uses `VideoEncoder` with the negotiated codec, falling back to H.264 if the HEVC encoder can't be made. It starts at `request.maxBitrate`, caps above 5 MP at 30 fps, fills the four `VideoConfig` size fields and `cursor`, and calls `leave(abandoned: true)` on drops.
- `setRate` changes the encoder and `SCStreamConfiguration.minimumFrameInterval` through `updateConfiguration`.
- The agent advertises `["hevc", "h264"]` when HEVC encoding is supported and runs `.adaptive()`. `-rd.rateControl fixed` turns rate control off.
- The menu's stats line shows sent Mbit/s, codec, fps, relay and scale, with the viewer's latency on a second line. `-rd.rateLog YES` writes `rate.csv`.
- Deviation: the loopback viewer got no codec or link pickers. The self-test takes `-rd.selfTestCodec`, `-rd.selfTestLink wifi|5g|5g-poor|relay` and `-rd.selfTestSeconds` instead, and logs each `AgentStats` line. It runs the agent through `ThrottledTransport`.
- `-rd.noListen YES` keeps a second copy of the agent off the port. An argument like `-rd.listening NO` arrives as a string, so `restoreListening` ignored it.
- Checked on this Mac with the screen locked: HEVC and H.264 loopback streams at about 45 fps, and a 5G-poor link adds the expected 60 ms. The rate controller wasn't exercised, because the lock screen gives about 0.4 Mbit/s, below every limit. Backoff on a real link waits for the phone.

**Rate controller fix after the first real `rate.csv`** (M3 phone, mostly a still screen, RTT about 75 ms).

- What happened: two single frames (about 26 KiB each, the first after ten still seconds) took 113 ms and 73 ms
  to send. Each counted as overuse and cut to 0.375 × the target (0.75 × the "at least half" floor), so two
  hiccups took 2.33 Mbit/s to the 0.4 floor, where a still screen (never 70 % use) kept it. Decreases did not
  fire on empty intervals: the `reason` column is the reason of the last change and stays until the next one.
- **The cut uses what was delivered only when that says something about the link**: captures were refused, or
  at least half the target was delivered in the last second. Otherwise it cuts from the target (× 0.75).
- **The send-delay threshold adds the round-trip time** when it is known (`Tuning.sendDelayRttShare`, 1.0): a
  large frame on an idle connection needs about one round trip, whatever the link's rate. With the trace's RTT
  neither spike is overuse; `aSlowSendOnAStillScreenDoesNotCollapseTheBitrate` replays it both ways.
- Not changed: a still screen at a low target still does not grow by itself.

**Steps 9–10 (Mac app).**
- Takeover: when the same fingerprint connects while its session is still open, the old session gets `stop(reason: Bye.replaced)` and the new one is served. The connection log records the old one as `sessionEnded` with reason `"replaced"`, so `ConnectionLog` didn't change.
- The two-viewer self-test wasn't built: the loopback agent serves one connection at a time and bypasses admission, so it can't exercise this path. It waits for the device.
- Warm capture: one `ScreenVideoSource` (`warmWindow` 20 s) serves every session. `stop()` pauses; a `start` with the same display, size, fps, codec and cursor mode resumes with a keyframe of the last picture, restoring bitrate and fps. The cool-down timer tears it down.
- Revoke of the current device, Disconnect All and Listening off call `shutdown()` at once. The display-wake assertion is released 20 s after a session ends unless a new one started.
- Loopback (`-rd.selfTestReconnect YES`): the first frame took about 275 ms on the first connection and about 40 ms on the warm second. The first connection's time is mostly the handshake (about 200 ms).

**Step 7 (`TailscalePath`).**

- `TailscaleJSON.parsePath` finds the peer by any of its `TailscaleIPs` (addresses compared as bytes, so two
  spellings of one IPv6 address match). A non-empty `CurAddr` is direct, otherwise a non-empty `Relay` is the
  DERP region; neither, or no such peer, is `nil` (unknown). Key names checked against Tailscale on this Mac.
- A peer that is not exchanging traffic has no `CurAddr` and shows as relayed. During a session the viewer is
  active, but the very first poll at admission can say "relay" before the direct path is found; the 10 s poll
  corrects it, and the controller then climbs by probing.
- A path through a peer relay (`PeerRelay`) has a `CurAddr` and counts as direct.
- `TailscaleCLI.path(of:)` runs one uncached `status --json` (2 s timeout, like the other calls).

**Step 11 (local cursor, package).**

- `AgentSession.init(…, cursorShapes:)`. `"cursor"` is advertised exactly when a shape source **and** an input
  sink are given (positions and shapes travel on the input stream); the step 5 stripping is gone. A stream is
  local-cursor only if the viewer also negotiated the input stream.
- Shapes are sent **only to a viewer that lists `"cursor"`**: an M3 viewer reads the input stream with a 1 KiB
  frame limit and would drop the stream on a shape. The shape source is asked only while a local-cursor stream
  runs (not after `stopVideo`), at 30 Hz (`InputReceiver.localCursorInterval`) and on every report.
- IDs are 1…32, one per table slot; a 33rd image takes the slot of the one not seen for the longest time and
  is sent under its ID. A shape and the report that names it leave in one write, shape first. An image that
  does not encode (over 64 KiB, empty) gives `shapeID` 0.
- `CursorImage` is `Hashable`; a source must return the same bytes for the same cursor, or every poll sends it.
- `CursorPredictor`: `sent` and `received` take the time (`at:`, default now) so the 1 s staleness rule stays
  pure; `position(adding:)` applies the events still merging in the outbox (`InputOutbox.waiting`);
  `setDisplay(pointSize: nil)` (an agent that does not send the display's point size) makes relative moves
  unpredictable, so the position follows reports and touches. Each relative move is clamped to the display,
  as the Mac does. Extra: `reset()`, `pendingCount`.
- `ClientSession.cursor` is the predicted position whenever there has been a report, local-cursor stream or
  not; the app draws it only while `isCursorLocal`. The predictor is fed in the same lock that numbers the
  events, so a move is never counted twice. The shape cache holds what the agent sent (64 at most).

**Step 13 (client-side pieces for half B).**

- **The iOS app no longer compiles until it handles the two new `TrackpadOutput` cases**: add
  `case .pinch, .pinchEnded: break` (later: feed `ViewportController`) to the `switch` in `emit` in
  `Input/DirectTouchView.swift` and `Input/RemoteTrackpadView.swift`. The Mac app is not affected.
- Pinch recognition is behind `TrackpadConfiguration.pinchEnabled` (**off** by default), so a build that only
  adds the two cases behaves exactly as before. `pinchDecisionTravel` (10 pt) and `pinchMinChange` (8 %) are
  configuration too.
- The decision rule, refined: once a finger has moved 10 pt, it is a **scroll** if the centroid moved at least
  as much as the distance between the fingers changed; a **pinch** once that distance changed by more than 8 %
  of itself; otherwise still undecided. With §7's wording two fingers far apart (300 pt) closing slowly were
  taken for a scroll at the 10 pt mark. The first `pinch` output covers everything since the fingers landed.
  A pinch ends when either finger lifts; the remaining finger does nothing until it lifts too.
- `ViewportController.pinch(scale:anchor:translation:)`: `anchor` is where the fingers are now and what was
  under them before `translation` stays under them; pass the cursor's view point and no translation in trackpad
  mode. Along an axis where the picture is still smaller than the view it stays centred, so the anchor can
  drift on that axis at low zoom. `snapZoom` (1.08) is a property.
- `VideoSizePolicy.box`: with the native size known the box **is the picture** (the display aspect-fitted into
  the view, × the zoom step, at most native), not "long side first": in portrait that asks for 1320 × 858
  instead of a landscape screenful. Without the native size it is the view's pixels, long side first, as the
  M3 app does. Zoom goes to the nearest step (1 below 1.25, 1.5 below 1.75, 2 up to 2); above 2 the box is
  native. Sizes round up to even.
- `ReconnectPolicy`: every goodbye from the Mac is final (`replaced` above all: reconnecting would fight this
  device's own newer connection), as are `protocolError` and unknown reject codes. A local handshake timeout
  (`rejected(timeout)`) retries like a lost connection. The attempt must start inside the window.
- `ClientSession.setNetwork` sends a `ClientStats` at once while streaming; before a stream it travels with
  the first stats (within one timer tick of `videoConfig`). For a ceiling from the very first frame the app
  also sets `StartVideo.maxBitrate`.
- `stopVideo`, `agentStats` and the agent's ceilings were already in (steps 1 and 5). `AgentSession` still
  answers `stopVideo` with a plain `VideoSource.stop()`; warm capture (step 10) needs nothing else from it.

**Steps 8 and 12 (Mac app), and the iOS compile fix.**
- Step 8: each session polls `TailscaleCLI.path(of:)` every 5 s and feeds `setPath`. The agent remembers `session.videoRate.bitrate` at session end, in memory, keyed by device fingerprint and the device's last path kind. It passes that back as `.adaptive(startBitrate:)`. A forced relay wasn't tried.
- Step 12: `SystemCursorShapeSource` reads `+[NSCursor currentSystemCursor]` by selector (the Swift name is deprecated; the app builds without warnings). A main-thread timer samples at 30 Hz only while the session asks and stops after 2 s idle. PNGs are cached so the same cursor gives the same bytes.
  - Checked with `-rd.cursorSelfTest YES` while the screen was locked: a 56×80 @2x arrow, hot spot 10,10, a 1591 B PNG that stays the same across samples.
  - Whether it follows other apps' cursors (I-beam, resize) waits for an unlocked screen or the device.
  - Deviation: the loopback viewer doesn't draw the predicted pointer (the loopback agent has no input sink, so `"cursor"` isn't advertised there). The iOS step 18 is where it gets drawn.
- iOS: `DirectTouchView` and `RemoteTrackpadView` ignore `.pinch`/`.pinchEnded` until step 17.
- Not new: building the iOS app shows iOS 27 deprecation warnings in `RDMedia/VideoDisplaySink.swift` (`AVSampleBufferDisplayLayer.status`, `enqueue`, `flush`). `swift build` targets macOS and doesn't show them.

**Step 14 (iOS: HEVC and stats).**
- The hello lists `["hevc", "h264"]` and `"agentStats"`; `StartVideo.codec` is the first of those. HEVC is listed only when `VTIsHardwareDecodeSupported(kCMVideoCodecType_HEVC)` says so and **H.264 Only** (hosts screen, Video section, `rd.h264Only`) is off. The Simulator on this Mac has no HEVC decoder, so it always streams H.264.
- R4 fallback: a stream that was decoding and then needs a keyframe (the sink flushed: a frame failed to wrap or the layer failed) counts as a decode failure. Three HEVC failures in 5 s re-request the same box as H.264 for the rest of the session; the detailed overlay then says "HEVC failed". Frames that merely wait for a keyframe after a gap don't count.
- `StatsOverlay.swift`: compact `HEVC · 60 fps · 3.1 Mbit/s · 38 ms · direct`. Detailed adds the size (and native size, scale step), target / sent / received Mbit/s, RTT (ours, QUIC's, send delay), drops, refused frames, network, rate state and reason, the connect timeline (connected / established / configured / first frame, ms) and the input line. Off / Compact / Detailed is in the session's Input Mode menu, persisted as `rd.statsDisplay` (default Compact).
- fps and Mbit/s in the compact line are **measured on the phone** (displayed frames, received bytes, from successive `ClientStats`), so an M3 agent shows the same numbers; the path and rate state need `agentStats`.
- Untested until the device: HEVC decode and the R4 fallback on hardware; the overlay with a live `agentStats`. Checked: build, the hosts screen in the Simulator, the overlay's previews (M4 and M3 agent).

**Step 15 (iOS: scaling).**
- The first request is `VideoSizePolicy.box` for the screen's bounds × `nativeScale`, without the native size: the view's pixels, long side first, as M3 asked. After the first `videoConfig` (and 400 ms after any change of the view's size) the box becomes the picture (§6).
- A new box is sent only when it would change the picture: the app works out the agent's fit (same arithmetic as `ScreenVideoSource.fit`) for the old and the new box and skips the restart when both give the same size. Landscape on the 18 Pro Max: 2868 × 1320 and 2034 × 1320 both give 2032 × 1320, so nothing is sent. In portrait the first stream is re-requested once, from 2032 × 1320 down to 1320 × 858 (a keyframe; capture stays warm).
- An M3 agent sends no native size, so its box stays the long-side-first view box and never changes on rotation; it gets exactly the M3 request.
- `VideoDisplayView` frames the layer to `pictureRect` rounded to device pixels (`displayScale`) and clips; `.resizeAspect` stays for the moment between a new config and its first frame.
- Untested until the device: that the unzoomed picture is really 1:1 (no resampling) and the restart on rotation. Checked: build and the arithmetic above.

**Step 16 (iOS: reconnect, background, network).**
- Auto-reconnect runs only for a session that **was streaming**: a first connect that fails still shows the error and the Reconnect button. Each lost session asks `ReconnectPolicy` (elapsed from the moment the working session was lost); streaming again calls `succeeded()`. While it retries, the last frame stays on screen (the sink is flushed without removing the image) under a "Reconnecting…" capsule, and input is off. Giving up shows the usual end screen.
- Background, against an agent that lists `"stopVideo"`: `releaseAll`, `stopVideo`, a background task and a 20 s timer; the capsule says "Resuming…". On return within the hold, `startVideo` with the current box and ceiling. When the hold runs out (20 s or iOS's expiration handler) the connection is dropped and the app reconnects on return. A connection that dies in the background also reconnects on return; the policy's window then starts at the return, not at the loss.
- Background against an **M3 agent** (no `"stopVideo"`): disconnect as before, then on return reconnect with the last frame held under the badge.
- `NetworkKind.swift`: `NWPathMonitor` as an `AsyncStream`. The kind is the interface the path uses; when the path uses only "other" (a VPN that takes the whole path), the first physical interface in `availableInterfaces`. Changes go to `ClientSession.setNetwork` at once.
- Ceiling (Q3): `StartVideo.maxBitrate` is 1.5 Mbit/s in Low Data Mode, the **Cellular Limit** setting on cellular (3 / **8** / 15 Mbit/s / No Limit; `rd.cellularLimit`), otherwise `nil`. "No Limit" sends 100 Mbit/s, because the agent applies its own 8 Mbit/s on cellular when the viewer sends no ceiling. A network change re-requests video (400 ms debounce) only if the ceiling changes and only against an M4 agent (it lists `"stopVideo"`); the agent's `ClientStats` ceilings apply in the meantime. An M3 agent ignores the field.
- Untested until the device: everything that needs a live agent: the background hold and resume, the 20 s limit under a real background task, reconnect after a lift or airplane mode, `NWPathMonitor` under Tailscale (whether the path reports Wi-Fi / cellular or only the tunnel), Low Data Mode. Checked in the Simulator: a first connect to a dead address is not retried by itself, and going to the background while connecting reconnects on return.

**Step 17 (iOS: pinch-zoom).**
- `SessionModel.viewportController` (a `ViewportController`); `viewport` is its `mapping`, and the video layer, direct touch and the pointer all use it. A new epoch keeps the zoom and centre (`setSizes`); a new connection (not a reconnect) resets it.
- Pinch is on for both touch views through `SessionModel.inputConfiguration` (the user's configuration with `pinchEnabled = true`), so the tuning sheet's Reset can't turn it off. Both views pass `.pinch` / `.pinchEnded` to `SessionModel.pinch`.
- Trackpad mode zooms about the **predicted pointer** (`ClientSession.cursor`; the fingers' centroid before the first report) with no translation; direct touch about the centroid, panning with it. While zoomed in trackpad mode a `CADisplayLink` (`FrameTicker`) runs `follow(cursor)`; it stops when unzoomed, in direct touch, or when not streaming. The model assigns the controller only when a step changed it, so an idle frame redraws nothing.
- Direct touch has no one-finger pan while zoomed (one finger scrolls the Mac): the picture pans with a pinch's translation, as §7 says. Worth checking on the device whether that is enough.
- **Fit** (toolbar, only while zoomed) resets the zoom.
- Zoom-step re-request (§6 item 3): 400 ms after the fingers lift, the box uses the zoom, **only from an agent that sends its native size** (an M3 agent's picture is simply magnified). On cellular the zoom used for the box is capped at 1.5 (R7, without the "unless the link holds its target" part).
- Untested until the device: everything with touches (pinch vs. scroll, the feel of follow-the-pointer, detail after the re-request). Checked: build; the geometry is `ViewportController`'s, covered by the package tests.

**Step 18 (iOS: local cursor).**
- The hello lists `"cursor"` and every `StartVideo` asks for `cursor: "local"`. The pointer is drawn only while `ClientSession.isCursorLocal` (the agent's `VideoConfig.cursor == "local"` for this epoch), so an M3 agent, or an M4 agent without a shape source, keeps the pointer in the video and nothing is drawn twice.
- `CursorLayerView`: a `CALayer` moved from a `CADisplayLink` (`FrameTicker`) with actions off, at the predicted position minus the hot spot. Size: image points × `max(pictureScale, 0.6)`, `pictureScale` = picture width in view points ÷ `displayWidthPoints` (without that field, the picture's pixels ÷ 2). Hidden while the Mac's pointer is on another display or the position is unknown.
- Shapes: `cursorShape(id)` decoded with ImageIO; the last decoded shape is kept and compared, so a reused ID with a new image is decoded again. ID 0 or a shape that never arrived: the built-in arrow.
- Deviation: the arrow is drawn in code (a macOS-style black arrow with a white outline, 17 × 25 pt at 2×, hot spot at the tip), not an asset in `Assets.xcassets`.
- Deviation: in direct touch the pointer is drawn the whole time; the predictor puts it under the finger at the touch (the newest unacknowledged absolute move), so "only after the first report following a touch" was left out. Revisit if it flickers on the device.
- Untested until the device: everything visible (prediction feel, shapes from the Mac, pointer size at each zoom). Checked: build, and the arrow's outline rendered offscreen on this Mac.

**Rate controller fix after the airplane-mode trace** (`rate.csv`, 2026-12-04 01:11–01:13: two outages, then a
healthy link and a mostly still screen that stayed at 0.4–0.54 Mbit/s and half resolution for the session).

- **An outage is not capacity.** The resolution steps down only on overuse while the link delivered at least a
  quarter of the target over the last second (`Tuning.flowingShare`). The bitrate still falls during a stall.
- **Recovery to the last good rate.** A run of decreases remembers the rate it started from (or, if an increase
  less than 3 s earlier set it off while data was flowing, the rate before that increase). After 2 s without
  overuse (`recoverAfter`) the rate goes back to it at × 1.25 a second, with no 70 % use rule and no 4 s
  hold-off; state `rampUp`, reason `recover`. Above that rate the old rules apply unchanged.
- **A blamed probe pauses probing** for 10 s (`probePause`): with the fast way back, a link at its limit would
  otherwise be pushed over every 5 s instead of every 8.
- **Resolution comes back on link health, changing §4.2** (which said 30 s and 2 × the minimum bitrate): one
  step up after 10 s without overuse (`scaleUpAfter`), whatever the bitrate. A still screen never raises the
  bitrate, so the bitrate rule kept a healthy link at half size for good. The 30 s wait (`scaleUpAfterFailure`)
  applies only after a step up that was followed by overuse within 10 s.
- **Encoder drops** are never overuse, and count as using the target, so a starved encoder at the floor makes
  the rate grow (test `aStarvingEncoderCannotKeepTheRateAtTheFloor`). In the trace they were a symptom.
- On the trace (`afterAnOutageTheRateComesBackInSeconds`, `anOutageIsNotCapacity`): the scale never leaves 1;
  the target passes 1.7 Mbit/s 8 s after the last stalled second and is back at its old 2.9 Mbit/s 2 s later.
- The HEVC loopback test timed out about once in 30 full runs. Its burst of 40 frames fills the gate, which is
  overuse; with the tests' shortened timers a stalled machine let the controller reach the floor and step the
  resolution, and the restart lost the frames not yet emitted. The test now runs the controller's real timers
  (and its viewer waits 8 s for a late frame).

**Step 19: device acceptance, 2026-12-04, iPhone Duo, TestFlight builds 202612040057 and 202612040105.**
- The owner's checklist passed: HEVC with the stats overlay, sharper picture and the rotation re-request, background resume, reconnect after airplane mode, pinch-zoom with follow and Fit, the local pointer with the Mac's shapes, and the cellular ceiling.
- Two bugs found, both fixed:
  - The session toolbar menu flickered, because `SessionView` read the 1 Hz stats and the per-frame viewport. Fixed in e549358: the overlays read through `Isolated`, and `isZoomed` is stored.
  - Zoomed text was soft. An airplane-mode outage had walked the resolution down to 0.5, and a still screen never recovered it. Fixed in the rate controller in 9811760; the owner confirmed crisp text afterwards.
- Not tried: an iPad, and a forced relay path. The constants are tuned only by that one trace.
