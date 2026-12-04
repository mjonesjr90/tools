# M7 design: Clipboard

Status: done (2026-12-04). Scope: milestone M7 of [PLAN.md](PLAN.md) (the clipboard lines of §2.2, §2.3 and
§2.4, §4 item 5, and the paste-prompt row of §6). **Done before M6**: the owner swapped the order (PLAN §8), and
nothing here needs the display list. Builds on [M4-DESIGN.md](M4-DESIGN.md) §2 (additive wire changes, feature
strings, `ClientStats.network`) and §13 R1 (guarded agent updates), and on [M5-DESIGN.md](M5-DESIGN.md) §3.4 (the
toolbar and the laptop pose's control row).

**Done when:** text, rich text and images copied on the Mac during a session are on the phone's clipboard within
a second, with nothing to tap; what was copied on the phone reaches the Mac's clipboard with one tap, or with none
when the owner has allowed it; neither side ever sends back what it has just received; a large image never makes
the picture or the pointer stutter; and no log line on either side contains clipboard contents.

**Shape of the milestone:** one new stream kind in use, four small control messages, one feature string. **The
protocol version stays 1.** The Mac agent changes (it reads and writes `NSPasteboard`), so it is redeployed with
`scripts/deploy-agent.sh`. An M5 phone keeps working against the M7 agent and the reverse (§3.5).

**Not in M7:** files and Finder copies (M9), HTML and web archives (a type code is reserved), clipboard history,
sending the phone's clipboard as part of a ⌘V key press, drag and drop, more than one item per copy.

Markers: **[V]** = read in the Xcode 27.2 SDKs (`UIPasteboard.h`, `UIPasteControl.h`, the UIKit and SwiftUI
`.swiftinterface`, AppKit's `NSPasteboard.h`) or in this package's code. **[V, run]** = seen in a throwaway app
on the **iPhone 17 simulator, iOS 27.2**, or in a throwaway app on **this Mac, macOS 27.2.1** (§8). **[A]** =
assumed; the step that first uses it confirms it. Nothing here was run on a real iPhone.

## 1. Decisions at a glance

| Topic | Decision |
|---|---|
| Protocol version | **Stays `1`.** Feature `"clipboard"` on both sides; `StreamKind.clipboard` (`0x04`, reserved since M1) comes into use; four new control messages. Older peers ignore all of it **[V: code]** (§3.5). |
| Transfer | **One unidirectional stream per copy**, opened by the side that has the new clipboard, closed with FIN. The body is one binary `ClipboardTransfer` (§3.2). Video frames already travel this way, so a clipboard never sits in front of input, control or a frame. |
| Types | Plain text (UTF-8), RTF, one image (PNG; JPEG passed through from the phone). One item per copy, every representation of it in one transfer. |
| Size caps | Text 1 MiB, RTF 2 MiB, image 8 MiB, enforced by the sender and again by the receiver. RTF over the cap is dropped and the plain text kept; an image over the cap is not sent and the UI says so. On cellular the image cap is lower (Q4). |
| Mac → phone | **Automatic.** The agent polls `NSPasteboard.general.changeCount` every 500 ms **only while a viewer that listed `"clipboard"` is connected**, and reads the contents only when the count has moved. Writing the phone's clipboard needs no permission and shows no prompt **[V, run]**. |
| Phone → Mac | **On demand by default:** a system Paste button in a small clipboard panel; it never prompts **[V, run]**. **Automatic on return to the app** is a setting (Q1): quiet only once iOS's per-app *Paste from Other Apps* is set to *Allow*. The app can tell that the phone has something new without reading it (`changeCount`, `hasStrings`, `hasImages` are free **[V, run]**), so the panel's icon shows a dot instead of the app guessing. |
| At connect | Nothing is sent by either side (Q2). Each side takes the clipboard it finds as its baseline. *Get Mac Clipboard* in the panel fetches on demand. |
| Echo suppression | Three rules, in a pure `ClipboardEchoFilter` (§5.2): a change count that our own write produced is ignored; content whose SHA-256 equals what we last received or last sent is not sent; a transfer whose digest equals what is already there is acknowledged and not written. |
| Private items | The Mac skips items marked concealed, transient or auto-generated (the `org.nspasteboard.*` convention password managers use), Universal Clipboard placeholders, and anything with a file URL (Q3). |
| Universal Clipboard | What we write is marked local to the device (`UIPasteboard.OptionsKey.localOnly`, `NSPasteboard.ContentsOptions.currentHostOnly` **[V]**), so Handoff does not re-broadcast it and the two mechanisms cannot chase each other (Q5). |
| Pacing | A transfer is written in 16 KiB pieces. While video is streaming the sender keeps it under half the video target bitrate (at least 1 Mbit/s); with no video it is not paced. Constants are configuration **[A]** (§5.3). |
| Mac permission | **None today.** A background `LSUIElement` app reads the general pasteboard on macOS 27.2.1 with no alert **[V, run]**. AppKit documents an "ask" behaviour (`NSPasteboard.accessBehavior`, macOS 15.4+ **[V]**) that this Mac does not apply; the agent reads the property and reports it, so a later macOS that does apply it shows as a status, not as a silent failure (§2.2, R2). |
| Logging | Types and byte counts only. `ClipboardContent` prints as a summary whatever asks (`description`, `debugDescription`, `Mirror`), and a test holds that. No `ConnectionEvent` case is added. |
| Modules | No new package product, no project-file edit, no entitlement, no Info.plist key. New files in `RDProtocol` and `RDSession`. |

## 2. What the systems do (measured)

### 2.1 iOS 27.2: what prompts and what does not

All **[V, run]** on the simulator unless marked. Two throwaway apps with different bundle IDs: one wrote an item
(text + RTF + PNG), the other read it.

| Call on `UIPasteboard.general`, content from **another app** | Result |
|---|---|
| `changeCount`, `numberOfItems`, `hasStrings`, `hasImages`, `hasURLs`, `types`, `contains(pasteboardTypes:)`, `itemProviders[…].registeredTypeIdentifiers` | Answered in under 1 ms. No authorization request in the pasteboard daemon's log, no TCC record. |
| `detectPatterns(for:)` | Answered. No authorization request. |
| `string`, `data(forPasteboardType:)`, `image` (programmatic read) | The daemon logs *"Paste requires user authorization. Prompting…"* and a `kTCCServicePasteboard` record appears for the app. **In the simulator no alert was drawn**: the request came back refused in 5–13 ms, the read returned `nil`, and further reads of the same item were *"denied silently"*. On a device this is the *Allow Paste* alert **[A]**. A tap on our own button made no difference: a programmatic read is treated the same with or without a touch. |
| The same reads with the app's pasteboard authorization set to *allowed* (the record's value changed from 3 to 2 in the simulator's TCC database) | Text, RTF, PNG and `image` returned in 3–12 ms, **at launch, with no touch**; the daemon logs *"Paste allowed but announced"* (the "pasted from" banner **[A]**). That the Settings row *Paste from Other Apps → Allow* stores exactly this is **[A]**. |
| SwiftUI `PasteButton(payloadType: String.self)` and `PasteButton(supportedContentTypes:payloadAction:)`, tapped | *"Paste allowed silently."* The string arrived; the providers listed `public.rtf`, `public.png`, `public.utf8-plain-text`. No record needed. |

| Other facts | |
|---|---|
| Reading back what the app itself wrote | No authorization, 2–9 ms. |
| `setItems([[text, rtf, png]], options: [.localOnly: true])` | One item with three representations; `changeCount` + 1; `UIPasteboard.changedNotification` fires for our own write. |
| Writing from the background, 3 s after leaving the app, inside a background task | Worked: `changeCount` + 1 and the other app read it. Device **[A]**. |
| `UIApplication.openSettingsURLString` from an app with no Settings page of its own | Opened the root of Settings. Whether it opens the app's page once the *Paste from Other Apps* row exists is **[A]**. |
| The simulator's pasteboard | Mirrors the Mac's (items carry `com.apple.coredevice.dtpasteboardd.sync`). A simulator test against an agent on the same Mac therefore loops through the host; §6 works around it. |

Read in the SDK **[V]**: `UIPasteboard.h` has nothing newer than the iOS 15 detection calls, apart from the typed
`UIPasteboard.ChangedMessage` (iOS 26). There is **no iOS counterpart of `NSPasteboard.accessBehavior`**: an app
cannot ask whether it is on *Ask*, *Deny* or *Allow*. `UIPasteControl` (iOS 16) takes a
`UIPasteConfigurationSupporting` target and a `Configuration` (display mode, corner style, colours); its title is
the system's and cannot be ours. `simctl privacy` has no pasteboard service.

**What follows for the design.** The only prompt-free ways to read the phone's clipboard are the system Paste
button, or programmatic reads once the owner has chosen *Allow* for the app. Everything needed to decide
*whether* to read (did it change, is there text or an image) is free. So: Paste button by default, automatic as an
opt-in, and never a programmatic read the user did not ask for while the setting is off.

### 2.2 macOS 27.2.1: reading the general pasteboard from a background agent

**[V, run]**: a throwaway `LSUIElement` app with a bundle ID the system had never seen, ad-hoc signed, started
with `open`, not active, read a string that `pbcopy` had put on the general pasteboard.

| Call | Result |
|---|---|
| `NSPasteboard.general.accessBehavior` | `.alwaysAllow` (2), before and after the read. Not `.default`, which the header describes as "ask upon programmatic access". |
| `changeCount`, `types`, `pasteboardItems`, `canReadItem(withDataConformingToTypes:)` | Under 3 ms together. |
| `string(forType: .string)` (present), `data(forType:)` for RTF, PNG, TIFF, HTML (absent, `nil`) | 1 ms. The string came back. **No alert, nothing blocked.** |
| The same with `defaults write <bundle id> EnablePasteboardPrivacyDeveloperPreview -bool yes` (the macOS 15.4 preview switch) | No difference. |

Read in the SDK **[V]**: `NSPasteboard.AccessBehavior` (`default`, `ask`, `alwaysAllow`, `alwaysDeny`; macOS
15.4) with the per-app choice in System Settings "for any app that has triggered a pasteboard access alert";
`detectPatterns(for:)` and `detectMetadata(for:)` do not notify; `changeCount` is outside all of it;
`prepareForNewContents(with: .currentHostOnly)` keeps a write off other devices. So the mechanism exists and this
macOS does not turn it on for our kind of app. **Not verified:** the Developer ID–signed agent itself (step 4 looks
at `accessBehavior` and at the first real read), and whether a later macOS switches the default to *ask* (R2).

### 2.3 This package

| Fact **[V: code]** | Consequence |
|---|---|
| `StreamKind.clipboard = 0x04` and `MessageKind.clipboard = 0x03` have been reserved since M1. | No renumbering. `MessageKind.clipboard` stays reserved for the TCP fallback, as video's is. |
| `AgentSession.accept` and `ClientSession.receive` drain a stream of a kind they do not serve and carry on. | A clipboard stream sent to an M5 peer by mistake is harmless. |
| `ControlCodec` decodes an unknown `type` to `.unknown`; both handshakes return no action for it. | New control messages need no version bump. |
| `QUICOptions.initialMaxUnidirectionalStreams = 64`, set on both sides; the agent has opened one stream per frame since M1. The **client** has never opened a unidirectional stream. | Phone → Mac transfers are the first: a QUIC loopback test in step 3 **[A]**. |
| Connection flow-control window 8 MiB, per stream 2 MiB, topped up as the receiver reads. | An 8 MiB image shares the window with video; the receiver reads without waiting, and the sender paces (§5.3). |
| `TransportStream` has no reset. | A superseded transfer is ended early with FIN; the short body fails to decode and is dropped (§3.2). |

## 3. Wire protocol (`RDProtocol`)

### 3.1 Feature

```swift
extension Capabilities {
    /// Agent: has a pasteboard and serves clipboard transfers. Client: sends and accepts them.
    public static let clipboardFeature = "clipboard"
}
```

Clipboard traffic exists only when **both** sides list it. The agent lists it exactly when it was given a
`LocalClipboard` (§4.2), as `"input"` follows the sink.

### 3.2 The clipboard stream

Unidirectional, opened by the sender, either side. First byte `0x04`, then one transfer, then FIN.

| Field | Size | Notes |
|---|---|---|
| `format` | u8 | `1`. A receiver that reads another value drops the stream. |
| `reason` | u8 | `0` copy (the sender's clipboard changed), `1` requested (the answer to `clipboardRequest`, or the user's own Paste tap). Unknown values are treated as `0`. |
| `sequence` | u32 | The sender's counter for this session, from 1. The receiver applies a transfer only if it is newer than the last one it applied from that peer. |
| `count` | u8 | Representations, 1…8. |
| per representation | u8 `type`, u32 `length`, bytes | `1` UTF-8 text, `2` RTF, `3` PNG, `4` JPEG, `5` reserved for HTML. **Unknown types are skipped by their length**, so types can be added later without a new feature. At most one of each; at most one image. |

Big-endian, as everywhere. The receiver reads the 7-byte head first, then the rest up to its own
`ClipboardLimits.maxTransferBytes`; a body that announces more is answered `tooLarge` and drained without being
kept. A body cut short (the sender superseded it, or the connection went) does not decode and is dropped without
an answer.

```swift
public struct ClipboardType: RawRepresentable, Sendable, Hashable {     // open set, like Reject.Code
    public var rawValue: UInt8
    public static let text = ClipboardType(rawValue: 1), rtf = ClipboardType(rawValue: 2),
                      png = ClipboardType(rawValue: 3), jpeg = ClipboardType(rawValue: 4)
    public var isImage: Bool { get }
}

/// One copy: the same thing in up to three forms. Never prints its bytes (§4.1).
public struct ClipboardContent: Sendable, Equatable {
    public struct Representation: Sendable, Equatable { public var type: ClipboardType; public var data: Data }
    public private(set) var representations: [Representation]     // text, rtf, image order
    public init(text: String? = nil, rtf: Data? = nil, image: (type: ClipboardType, data: Data)? = nil)
    public var isEmpty: Bool { get }
    public var summary: ClipboardSummary { get }                  // types and byte counts
    public var digest: ClipboardDigest { get }                    // SHA-256 over (type, length, bytes) in order
}

public struct ClipboardSummary: Sendable, Equatable, Codable, CustomStringConvertible {
    public var types: [UInt8]; public var bytes: [Int]            // "text 1.2 KB + png 340 KB"
}

public struct ClipboardLimits: Sendable, Equatable, Codable {
    public var maxTextBytes = 1 << 20, maxRTFBytes = 2 << 20, maxImageBytes = 8 << 20
    public var maxTransferBytes: Int { get }                      // the three, plus the head
    public static let textOnly: ClipboardLimits                   // image and RTF caps 0
    /// What may be sent of `content`: RTF over its cap is dropped; text or an image over its cap
    /// is dropped too. `nil` if nothing is left. `dropped` says what went, for the UI.
    public func fit(_ content: ClipboardContent) -> (content: ClipboardContent?, dropped: [ClipboardType])
}

public struct ClipboardTransfer: Sendable, Equatable {
    public enum Reason: UInt8, Sendable { case copy = 0, requested = 1 }
    public var sequence: UInt32; public var reason: Reason; public var content: ClipboardContent
}

public enum ClipboardCodec {
    public static let headSize = 7
    public static func encode(_ transfer: ClipboardTransfer) -> Data
    public static func decodeHead(_ bytes: some Collection<UInt8>) throws(ClipboardCodecError) -> (sequence: UInt32, reason: ClipboardTransfer.Reason, count: Int)
    public static func decode(_ data: Data, limits: ClipboardLimits) throws(ClipboardCodecError) -> ClipboardTransfer
}
```

Text is valid UTF-8 with no NUL; anything else fails the decode. The decoder never trusts a length it has not
checked against the bytes it holds and against the limits.

### 3.3 Control messages (JSON, on the control stream)

| Message | Direction | Body | Meaning |
|---|---|---|---|
| `clipboardPolicy` | client → agent | `{ push: Bool, limits: ClipboardLimits }` | Whether the agent may send copies unasked, and how large. Sent after `helloAck` and whenever the setting or the network changes (Wi-Fi ↔ cellular, Low Data Mode). Until it arrives the agent sends nothing. |
| `clipboardStatus` | agent → client | `{ canRead: Bool, canWrite: Bool, reason: String? }` | Sent after `helloAck` and on change. `reason`: `"off"` (sharing switched off in the agent's menu), `"denied"` (macOS refuses the read), `"ask"` (macOS will ask at the Mac). Like `inputStatus`. |
| `clipboardRequest` | client → agent | `{ limits: ClipboardLimits }` | *Get Mac Clipboard*: send what is there now, once, as `reason = requested`, whatever the policy and the echo filter say. |
| `clipboardAck` | receiver → sender | `{ sequence: UInt32, result: String, summary: ClipboardSummary? }` | `"applied"`, `"unchanged"` (the same content was already there), `"tooLarge"`, `"unsupported"` (no type we know), `"refused"` (sharing off, or private item for a request), `"empty"` (a request found nothing to send; `sequence` 0), `"failed"`. An open set, stored as a string. |

```swift
public struct ClipboardPolicy: Sendable, Equatable, Codable { public var push: Bool; public var limits: ClipboardLimits }
public struct ClipboardStatus: Sendable, Equatable, Codable { public var canRead: Bool; public var canWrite: Bool; public var reason: String? }
public struct ClipboardRequest: Sendable, Equatable, Codable { public var limits: ClipboardLimits }
public struct ClipboardAck: Sendable, Equatable, Codable {
    public struct Result: RawRepresentable, Sendable, Hashable, Codable { … }      // as VideoFailed.Code
    public var sequence: UInt32; public var result: Result; public var summary: ClipboardSummary?
}
extension ControlMessage {
    case clipboardPolicy(ClipboardPolicy), clipboardStatus(ClipboardStatus)
    case clipboardRequest(ClipboardRequest), clipboardAck(ClipboardAck)
}
```

Handshakes: all four are outside the state machines and handled by the sessions, as `inputStatus` and
`agentStats` are. `AgentHandshake`: before `hello` they are a `protocolError` (as `stats` is); `clipboardStatus`
from a client is "agent-only". `ClientHandshake`: `clipboardPolicy` and `clipboardRequest` from an agent are
"client-only". Both apps switch over `ControlMessage` only inside the package **[V: M4 §2.2]**, so no app code
breaks.

### 3.4 Why a stream per copy and not one long clipboard stream

| | One stream per copy (chosen) | One long bidirectional stream |
|---|---|---|
| A new copy while an 8 MiB image is still going | Its own stream; the old one is ended early. | Waits behind the image. |
| Framing | The stream is the frame, as for video. | Needs frames up to 12 MiB or chunk reassembly. |
| An old peer | Drains it. | Drains it. |
| Cost | A stream per copy, a few a minute at most. | None. |

### 3.5 Compatibility

| Client | Agent | Result |
|---|---|---|
| M5 | M7 | No `"clipboard"` in `hello`: the agent never polls the pasteboard, never opens a clipboard stream, sends no `clipboardStatus`. Everything else as today. |
| M7 | M5 | No `"clipboard"` in `helloAck`: the app hides the clipboard panel and sends nothing. |
| M7 | M7 | Everything. |

`RDProtocolTests` pins this with frozen M5 JSON, as `M3CompatibilityTests` does for M3.

## 4. API contract

### 4.1 Package: `RDProtocol`

§3.2 and §3.3. `ClipboardContent`, `Representation` and `ClipboardTransfer` conform to `CustomStringConvertible`,
`CustomDebugStringConvertible` and `CustomReflectable`, all returning the summary: a stray `print`, `"\(…)"`,
`dump` or `os.Logger` interpolation cannot put contents in a log. `ClipboardDigest` is 32 bytes and prints as its
first four.

### 4.2 Package: `RDSession`

```swift
/// A device's general pasteboard, as the sessions see it. The Mac agent and the iOS app each implement it.
public protocol LocalClipboard: Sendable {
    /// Cheap and never touches contents. Changes on every write, ours included.
    func changeCount() async -> Int
    /// The clipboard now. Called only after the count moved (agent) or when the user asked (both).
    func read(limits: ClipboardLimits) async -> ClipboardRead
    /// Replaces the clipboard. Returns the change count once the write is complete, or `nil` if it failed.
    func write(_ content: ClipboardContent) async -> Int?
    /// Whether reads and writes can work at all right now.
    func status() async -> ClipboardStatus
}

public enum ClipboardRead: Sendable, Equatable {
    case content(ClipboardContent, dropped: [ClipboardType])
    case empty                    // nothing of a type we carry
    case skipped(Skip)            // deliberately not read
    case denied                   // the system refused
    public enum Skip: Sendable, Equatable { case concealed, transient, files, remote, tooLarge }
}

/// Decides what is an echo (§5.2). A value type with no clock and no I/O.
public struct ClipboardEchoFilter: Sendable {
    public init(baselineChangeCount: Int)
    /// The local count moved to `count`: is it worth reading?
    public func shouldRead(changeCount count: Int) -> Bool
    /// Read after a change: send it?
    public mutating func shouldSend(_ digest: ClipboardDigest, changeCount: Int) -> Bool
    /// A transfer arrived: write it, or is it already there?
    public func shouldWrite(_ digest: ClipboardDigest) -> Bool
    public mutating func didWrite(_ digest: ClipboardDigest, changeCount: Int)
    public mutating func didSend(_ digest: ClipboardDigest)
}

/// What the app shows; never contents.
public enum ClipboardEvent: Sendable, Equatable {
    case status(ClipboardStatus)
    case received(ClipboardSummary)                       // written to this device's clipboard
    case sent(ClipboardSummary, ClipboardAck.Result)      // the peer's answer; `.failed` on a 10 s timeout
    case notSent(ClipboardRead.Skip)                      // a local copy that was held back
}
```

**`AgentSession`**: `init(…, clipboard: (any LocalClipboard)? = nil)`. With one, `"clipboard"` is advertised.
Once a viewer that lists it is established: baseline = `changeCount()`; `clipboardStatus` is sent; a loop asks
`changeCount()` every `Configuration.clipboardPollInterval` (500 ms) **while the policy says `push`**, and on a
change reads, filters, fits to the policy's limits and sends. `clipboardRequest` reads and sends once. An inbound
clipboard stream is decoded against `Configuration.clipboardLimits`, written, and acknowledged.
`setClipboardEnabled(_:)` is the menu's switch. `nonisolated let clipboardEvents: AsyncStream<ClipboardEvent>`.

**`ClientSession`**: `init(…, clipboard: (any LocalClipboard)? = nil)`. It does **not** poll: the app decides
when the phone's clipboard may be read (§2.1).

```swift
extension ClientSession {
    public var clipboardStatus: ClipboardStatus? { get }       // nil: the agent has no clipboard
    public nonisolated let clipboardEvents: AsyncStream<ClipboardEvent>
    public func setClipboardPolicy(_ policy: ClipboardPolicy) async
    /// Sends what the app has read (Paste button or programmatic). Filters echoes unless `force`.
    /// Returns the agent's answer, `.unchanged` for an echo, `.failed` after 10 s.
    @discardableResult public func sendClipboard(_ content: ClipboardContent, changeCount: Int, force: Bool = false) async -> ClipboardAck.Result
    public func requestClipboard(limits: ClipboardLimits) async
}
```

Inbound transfers are written through the `LocalClipboard` and acknowledged by the session; the app only sees
`.received`. A `RecordingClipboard` (in-memory, scriptable) ships beside `RecordingInputSink` for tests and the
loopback viewer.

### 4.3 Mac agent **[mac-app]**

`MacPasteboard: LocalClipboard`, main-actor, around a given `NSPasteboard` (the general one in production, a
uniquely named one in the self-test, so a test never touches the owner's clipboard).

| | |
|---|---|
| `changeCount()` | `pasteboard.changeCount`. The only call made when nothing changed. |
| `read` skips, in this order, from `types` alone | `org.nspasteboard.ConcealedType`, `…TransientType`, `…AutoGeneratedType` → `.skipped(.concealed / .transient)`; `com.apple.is-remote-clipboard` → `.remote` (reading it would pull the data over Handoff **[A]**); `public.file-url` → `.files`. |
| `read` takes | Text: `.string`. RTF: `.rtf` (RTFD is not flattened; the plain text goes). Image: `.png` as it is, else `.tiff` re-encoded to PNG with `NSBitmapImageRep`; over the cap → dropped. `nil` for a type that `types` lists → `.denied`. |
| `write` | `prepareForNewContents(with: .currentHostOnly)`, then `setString`, `setData(_:forType: .rtf)`, `setData` for `.png` or `public.jpeg`; returns `changeCount` afterwards. |
| `status()` | From `accessBehavior`: `.alwaysDeny` → `canRead: false, reason: "denied"`; `.ask` → `reason: "ask"`; plus the menu's switch. |

`AgentController` passes it to `AgentSession`. Menu: a **Share Clipboard** switch (`rd.clipboard`, on by default),
and a status line: *Clipboard: text 1.2 KB → iPhone, 14:02* or *Clipboard: macOS is blocking access*. Launch
argument `-rd.clipboard off`. The loopback viewer gets the same panel as the phone, on a named pasteboard.

### 4.4 iOS app **[ios-app]**

`PhonePasteboard: LocalClipboard`, main-actor.

| | |
|---|---|
| `write` | `UIPasteboard.general.setItems([[ "public.utf8-plain-text": …, "public.rtf": …, "public.png" or "public.jpeg": … ]], options: [.localOnly: true])` **[V, run]**. |
| `read` | From item providers (the Paste button's, or `UIPasteboard.general.itemProviders` for the automatic path): `public.utf8-plain-text`, `public.rtf`, then `public.png`, else `public.jpeg` as it is, else any `public.image` re-encoded to JPEG. `nil` data for a listed type → `.denied`. |
| `changeCount()` | `UIPasteboard.general.changeCount`. |

**Clipboard panel.** One more session control, *Clipboard* (`clipboard` symbol), in `SessionControls`, so it is
in the toolbar and in the laptop pose's control row alike. It opens a popover:

- the system **Paste** button (`PasteButton(supportedContentTypes: [.utf8PlainText, .rtf, .png, .jpeg, .image])`),
  captioned *Send this device's clipboard to the Mac*; its tap calls `sendClipboard(…, force: true)`;
- **Get Mac Clipboard** (`requestClipboard`);
- one status line from `ClipboardEvent` (*Sent: text 1.2 KB*, *Image too large (11 MB)*, *Mac clipboard is
  private, not sent*);
- hidden entirely when the agent has no `"clipboard"`.

The icon carries a dot while `changeCount` differs from the last count sent or received and `hasStrings ||
hasImages`: the phone has something the Mac has not. `visibilityPriority(.low)`: it is the sixth item, and M5
measured that five fit the outer display's bar, so there it lives in the overflow menu.

**Settings** (`SessionSettings`, with the hosts screen's other switches):

| Key | Default | |
|---|---|---|
| `rd.clipboardFromMac` | on | `ClipboardPolicy.push`. |
| `rd.clipboardAutoSend` | off (Q1) | On `scenePhase == .active` with a changed count: read programmatically and send. If the session is still reconnecting, once it is established. |
| `rd.clipboardCellularImages` | 1 MiB (Q4) | The image cap in the policy and for sends while `NetworkKind` is cellular. Low Data Mode: `ClipboardLimits.textOnly`. |

The first time *Send automatically* is switched on, a short note explains the iOS prompt and offers a button to
the app's Settings page, where *Paste from Other Apps* can be set to *Allow*.

## 5. Behaviour

### 5.1 The two directions

**Mac → phone.** Copy on the Mac → within 500 ms the agent sees the count move → `read` → not private, not an
echo → fitted to the client's limits → stream → the phone writes it → `clipboardAck applied` → both UIs show the
summary. Text is on the phone in well under a second on any path; an image takes its size over the pace (§5.3).

**Phone → Mac, on demand.** Open the panel, tap Paste → providers → `ClipboardContent` → stream → the Mac writes
it → ack → *Sent*. Then ⌘V on the Mac.

**Phone → Mac, automatic** (setting on). The app becomes active → the count differs from the last one handled →
programmatic read → send. With iOS on *Ask* this shows the system alert each time there is new content; on
*Allow* nothing but the system's banner **[A]**. A `nil` read (refused) is `.denied`: the dot stays and the
panel's Paste button still works.

**Latest copy wins.** There is one clipboard per device and no merge: a Mac copy that arrives replaces whatever
the phone held, sent or not.

### 5.2 Echo suppression

| Step | Mac | Phone |
|---|---|---|
| 1. Copy "A" on the Mac | count 10 → 11; digest *a* is new → send; `lastSent = a` | |
| 2. | | receives *a*; `shouldWrite`: yes → write, count 40 → 41; `lastApplied = (a, 41)` |
| 3. The app comes forward | | count 41 is the one our write made → `shouldRead` false. Nothing is read: **no prompt, no echo.** |
| 4. Some app re-copies "A" on the phone | | count 42; read; digest *a* = `lastApplied` → not sent |
| 5. Copy "B" on the phone, tap Paste | | digest *b* → send; `lastSent = b` |
| 6. | receives *b* → write, count 11 → 12; `lastApplied = (b, 12)` | |
| 7. Next poll | count 12 is our own → no read | |
| 8. A clipboard manager on the Mac rewrites "B" | count 13; read; digest *b* = `lastApplied` → not sent | |
| 9. *Get Mac Clipboard* while "B" is on both | sends *b* as `requested` (requests bypass the filter) | `shouldWrite`: already there → ack `unchanged`, no write |

The digest covers the representations in the order sent, so the same text with and without RTF are different
copies; that costs at most one redundant transfer and can never loop, because rule 1 (our own change count) holds
regardless of content. The filter is per session and in memory. At connect each side's baseline is the count it
finds, so a reconnect sends nothing by itself.

### 5.3 Keeping video and input smooth

A separate stream removes head-of-line blocking, not the shared congestion window: 8 MiB pushed at once through
an 8 Mbit/s link would take the link for eight seconds and the rate controller would read it as congestion.

- The sender writes 16 KiB at a time and awaits each write.
- **Agent, while streaming:** at most `max(1 Mbit/s, 50 % of the video target bitrate)`, from
  `RateController`'s current rate. Not streaming (`stopVideo`, or no video yet): no pacing.
- **Client:** no video goes upstream; a fixed 4 Mbit/s keeps key and pointer events moving **[A]**.
- A newer copy ends the transfer in flight (§2.3).
- The numbers live in `AgentSession.Configuration` / `ClientSession.Configuration` and are tuned with
  `ThrottledTransport` in step 3 and on the device in step 8.

### 5.4 Privacy and security

- Clipboard traffic exists only inside an established session: mutual TLS, pinned, paired (M3). An unpaired
  device never gets past the handshake, so it can neither read nor set the Mac's clipboard.
- The agent touches clipboard **contents** only when a clipboard-capable viewer is connected, sharing is on, the
  policy says push, and the count has moved; otherwise it reads one integer twice a second, and with no viewer
  nothing at all.
- Private items are skipped by default (Q3). Nothing is kept: no history, no file; the only state is two digests
  and two integers per session.
- The agent's menu shows that a clipboard went to a device and when; the phone shows the same for the Mac.
- Logs: `clipboard sent text 1.2 KB + png 340 KB seq 7 applied`. The types make anything else hard to write
  (§4.1). The `ConnectionLog` file gets nothing new.

## 6. Testing

**`swift test`:**
- `ClipboardCodec`: round trips for every combination of types; an unknown type skipped by length; every cap at
  its boundary; truncation at every byte of a small transfer; invalid UTF-8; duplicate types; a length larger
  than the body; random-bytes fuzz (never crashes, never over-allocates).
- `ClipboardLimits.fit`: RTF dropped and text kept; image dropped; `textOnly`; nothing left.
- Redaction: `String(describing:)`, `String(reflecting:)` and `dump` of a content, a representation and a
  transfer contain none of the payload.
- `ClipboardEchoFilter`: the §5.2 table, step by step.
- Control messages: JSON round trips; frozen M5 shapes; both handshakes ignore the four in every state after
  `hello` and refuse the wrong direction.
- Sessions over `InMemoryTransport` with two `RecordingClipboard`s: Mac copy → phone write → ack → no echo;
  phone send → Mac write; nothing sent at connect; `push: false` stops the poll (the fake counts
  `changeCount()` calls); request while private → `refused`; oversize → `tooLarge` and nothing buffered beyond
  the cap; a second copy supersedes a slow first; either side without the feature → no stream, no status, and a
  clipboard stream sent anyway is drained; `status` changes reach the client; the 10 s ack timeout.
- Pacing over `ThrottledTransport` at 8 Mbit/s with a fake video source: during an 8 MiB transfer the video
  send delay stays under the rate controller's congestion threshold and input frames arrive within 100 ms.
- QUIC loopback: a client-opened unidirectional stream of 8 MiB arrives whole (§2.3).

**Mac only:** loopback viewer with the clipboard panel on a named pasteboard; `-rd.selfTest` gains a clipboard
scenario (both directions, an image, an echo check) on a uniquely named pasteboard; a manual pass on the general
pasteboard from TextEdit (RTF), Preview (image), a screenshot to the clipboard, Finder (file → skipped) and a
password manager (→ skipped).

**Simulator:** the panel in the six Duo poses; the dot; the Paste button's send. Turn off the Simulator's
automatic pasteboard sync first, or the Mac's clipboard arrives by itself (§2.1). The system alert cannot be seen
there.

**iPhone Duo, TestFlight build:** what only the device shows — the alert on *Ask*, the *Paste from Other Apps*
row and that *Allow* silences the automatic send, the banner, a background write inside the 20 s hold, Universal
Clipboard not re-broadcasting, paste of each type into Notes, Mail and Messages on the phone and into TextEdit,
Preview and a browser on the Mac, an 8 MiB image on Wi-Fi and a 1 MiB one on cellular with the stats overlay
open.

## 7. Open questions for the owner

Recommendation first in each.

1. **Phone → Mac: when?** (a) **A Paste button in the clipboard panel by default, plus a "Send automatically
   when I return" setting that is off until you turn it on** — recommended: the button never prompts, and the
   automatic path is only pleasant once you have set *Paste from Other Apps* to *Allow* for the app, which is one
   visit to Settings; (b) automatic by default, accepting the alert until *Allow* is set; (c) button only.
2. **What happens at connect?** (a) **Nothing is sent; only copies made during the session travel, and *Get Mac
   Clipboard* fetches on demand** — recommended: connecting never overwrites the phone's clipboard with something
   old; (b) the Mac's current clipboard is pushed at every connect.
3. **Private items on the Mac** (what a password manager marks as concealed). (a) **Not sent, with a switch in
   the agent's menu to include them** — recommended; (b) sent like anything else: it is your tailnet and your
   paired phone, and you may want a password on the phone.
4. **Images and data use.** (a) **8 MiB on Wi-Fi, 1 MiB on cellular with a setting, text only in Low Data Mode**
   — recommended: a screenshot of the whole Mac screen should be a few MiB as PNG **[A]**; (b) 8 MiB everywhere; (c) no images
   on cellular.
5. **Universal Clipboard.** (a) **What we write stays on that device** (not re-broadcast over Handoff) —
   recommended: no loops, and a Mac copy does not spread to your other Apple devices through the phone; (b) let
   it propagate as any copy does.

### Owner answers

2026-12-04, all five as recommended:

| # | Answer |
|---|---|
| 1 | Phone → Mac: the system **Paste** button in a clipboard panel; *send automatically on return* is an opt-in setting. |
| 2 | Nothing is sent at connect; only copies made during the session, plus **Get Mac Clipboard**. |
| 3 | Concealed (password-manager) items stay on the Mac; an agent-menu switch includes them. |
| 4 | Images up to 8 MiB on Wi-Fi and 1 MiB on cellular (a setting); text only in Low Data Mode. |
| 5 | Our writes stay local: no Universal Clipboard re-broadcast. |

## 8. What was verified, and how

**Read in the Xcode 27.2 SDKs:** §2.1's and §2.2's SDK paragraphs. Also `UIPasteboard.setItems(_:options:)` with
`.localOnly` and `.expirationDate`; `UIPasteboard.typeListString / typeListImage`; `PasteButton`'s three
initialisers (iOS 16); `NSPasteboard.PasteboardType` (`.string`, `.rtf`, `.rtfd`, `.png`, `.tiff`, `.html`,
`.fileURL`); `prepareForNewContents(with:)`; `clearContents()` returning the change count.

**Run, throwaway code, removed afterwards** (both simulator apps uninstalled, their TCC records deleted, the
simulator's and the Mac's pasteboards left empty as found):

| Spike | Result |
|---|---|
| iOS, app B probing app A's item | §2.1, first table, row 1 and 2. |
| iOS, app B reading app A's item, at launch and from a button | Authorization requested, refused without an alert in the simulator; TCC record value 3. |
| iOS, the same after setting the record to 2 | All four reads succeed with no touch. |
| iOS, both `PasteButton` forms | Allowed silently; text and three provider types. |
| iOS, write of text + RTF + PNG with `.localOnly`; read back; write from the background | §2.1, second table. |
| macOS, `LSUIElement` app with a new bundle ID reading a string set by `pbcopy` | §2.2. |

**Assumed, with the step that settles it:** the *Allow Paste* alert and its frequency on a device (8); the
Settings row and that *Allow* equals the TCC value tested (8); the banner (8); background writes on a device (8);
`.localOnly` and `.currentHostOnly` keeping Handoff out, and `com.apple.is-remote-clipboard` marking a Handoff
placeholder (4, 8); the signed agent reading without an alert (4); a client-opened unidirectional QUIC stream
(3); the pacing numbers (3, 8); `PasteButton` working inside a popover from a toolbar item and from the control
row (6); Mac apps accepting `public.png` / `public.jpeg` without a TIFF beside it (4); the settings URL opening
the app's own page (7).

## 9. Risks

| # | Risk | Mitigation |
|---|---|---|
| **R1** | **The iOS prompt makes automatic sending unusable**, or *Allow* does not silence it as the simulator suggests. | The default never needs it: the Paste button is prompt-free. Automatic is opt-in (Q1) with the note that points to Settings; the dot tells the user there is something to send without reading it. |
| **R2** | **A later macOS applies the "ask" behaviour to the agent**: an alert on the Mac's screen with nobody there, or silent `nil` reads. | The agent reports `accessBehavior` and a `nil` read as `clipboardStatus`, the menu says *macOS is blocking access*, and the phone's panel shows it; the fix is one switch in System Settings, reachable through the session itself. Phone → Mac writes are not affected. |
| R3 | An agent update goes wrong while the owner is away. | `scripts/deploy-agent.sh`, as M4 §13 R1: self-test (now with the clipboard scenario on a private pasteboard), automatic rollback. `-rd.clipboard off` and the menu switch disable the feature without a rebuild. |
| R4 | A large image starves video or input. | Caps, pacing, supersede (§5.3); the `ThrottledTransport` test; the cellular cap (Q4). |
| R5 | An echo loop through a path the filter does not know (Universal Clipboard, a clipboard manager that reformats). | Rule 1 holds regardless of content; our writes are local-only (Q5); the Mac skips Handoff placeholders. If a loop is still seen: a minimum of 1 s between sends per side, one line in `ClipboardEchoFilter`. |
| R6 | Secrets travel or are logged. | Private items skipped (Q3); content types that cannot print their bytes, with a test; no history; pinned mutual TLS. |
| R7 | The sixth toolbar item overflows on the Duo's outer display, or the Paste button does not work where we put it. | Low visibility priority; the panel is a popover, not a menu. If `PasteButton` misbehaves in a popover: a sheet, or `UIPasteControl` in a representable. |
| R8 | A paste on the Mac shows the wrong thing for some app (no TIFF, RTF without attributes). | Device acceptance covers the common apps; a lazily provided TIFF (`NSPasteboardItemDataProvider`) is the next step if one needs it. |
| R9 | The simulator's own pasteboard sync hides bugs or invents them. | Session logic is tested with fakes; the Mac path on named pasteboards; the simulator only for layout (§6). |

## 10. Implementation steps

Paths are relative to `tools/remote-desktop/`. `Kit/` = `Packages/RemoteDesktopKit/`, `Agent/` =
`Apps/MacAgent/MacAgent/`, `iOS/` = `Apps/iOS/RemoteDesktop/`. Synchronized folders: new source files need no
project edit. Each step leaves `swift test` green, both apps building, and the installed M5 phone working against
whatever agent is deployed.

**Split:** [package] steps are the architect's; [mac-app] and [ios-app] steps are the app engineer's. §3 and §4
are the contract. **Steps 1–3 wait for the owner's answers** only where they set defaults (Q2–Q4 are
configuration values, Q5 lives in the apps): the wire format and the types do not depend on any answer.

| # | Tag | Step | Files |
|---|---|---|---|
| 1 | [package] | Wire types of §3: the feature constant, `ClipboardType`, `ClipboardContent`, `ClipboardSummary`, `ClipboardDigest`, `ClipboardLimits`, `ClipboardTransfer`, `ClipboardCodec`; the four control messages in `ControlMessage`, `ControlCodec` and both handshakes; redaction; M5 compatibility tests. Nothing sends them yet. | `Kit/Sources/RDProtocol/Clipboard.swift`, `ClipboardCodec.swift` (new), `ControlMessage.swift`, `ControlCodec.swift`, `Handshake.swift`, `StreamKind.swift` (comment); `Kit/Tests/RDProtocolTests/ClipboardCodecTests.swift`, `ClipboardControlTests.swift`, `M5CompatibilityTests.swift` |
| 2 | [package] | `LocalClipboard`, `ClipboardRead`, `ClipboardEvent`, `ClipboardEchoFilter`, `RecordingClipboard`; the §5.2 table as tests. | `Kit/Sources/RDSession/LocalClipboard.swift`, `ClipboardEchoFilter.swift`, `RecordingClipboard.swift` (new); `Kit/Tests/RDSessionTests/ClipboardEchoFilterTests.swift` |
| 3 | [package] | The sessions: a shared `ClipboardChannel` (send with pacing and supersede, receive with limits, acks); `AgentSession` (feature, status, policy, poll loop, request, switch); `ClientSession` (§4.2). Session tests, the throttled pacing test, the QUIC client-stream test. | `Kit/Sources/RDSession/ClipboardChannel.swift` (new), `AgentSession.swift`, `ClientSession.swift`; `Kit/Tests/RDSessionTests/ClipboardSessionTests.swift`, `Support.swift`; `Kit/Tests/RDTransportTests/QUICLoopbackTests.swift` |
| 4 | [mac-app] | **Go/no-go.** `MacPasteboard` (§4.3); `AgentController` passes it in; the menu switch and status line; `-rd.clipboard`; the loopback viewer's panel; the self-test scenario. **Check on this Mac with the signed agent:** `accessBehavior`, a real read with no alert, the manual pass of §6. Deploy with `scripts/deploy-agent.sh`; the M5 phone must notice nothing. | `Agent/MacPasteboard.swift` (new), `AgentController.swift`, `AgentModel.swift`, `MacAgentApp.swift`, `LoopbackViewer.swift`, `LoopbackPair.swift` |
| 5 | [ios-app] | Mac → phone: `PhonePasteboard`; `"clipboard"` in `hello`; the session gets the pasteboard; `clipboardPolicy` from the settings and `NetworkKind`; the three settings on the hosts screen. | `iOS/PhonePasteboard.swift` (new), `SessionModel.swift`, `SessionSettings.swift`, `HostsView.swift` |
| 6 | [ios-app] | The clipboard panel: the control in `SessionControls` (toolbar and control row), the popover with the Paste button, *Get Mac Clipboard*, the status line, the dot. Check the six Duo poses in the simulator. | `iOS/ClipboardPanel.swift` (new), `SessionView.swift`, `SessionControlRow.swift`, `SessionModel.swift` |
| 7 | [ios-app] | Automatic send on becoming active (setting), held until the session is established; the first-time note with the Settings button; `.denied` handling. | `iOS/SessionModel.swift`, `ClipboardPanel.swift`, `HostsView.swift` |
| 8 | [ios-app] [mac-app] | **Device acceptance** (§6) from a TestFlight build; tune the pacing and the caps; then docs: README (clipboard, the *Paste from Other Apps* setting, what is not sent), PLAN decisions log, §11 below. | `README.md`, `docs/PLAN.md`, `docs/M7-DESIGN.md` |

## 11. Implementation notes and deviations

**Steps 1–3 (package).** As §3–4.

**Step 4 (Mac agent).**

- `-rd.clipboard off` (or `rd.clipboard` = NO) only turns **Share Clipboard** off at launch; the feature is
  still advertised, so a phone sees status `off`.
- **Include Private Items** (`rd.clipboardPrivate`, off by default) covers concealed, transient and
  auto-generated items; Handoff placeholders and files are always skipped.
- JPEG on the Mac pasteboard is read as is when there is no PNG or TIFF.
- A nil read reports `denied` until the change count moves.
- The self-test lives in `ClipboardSelfTest.swift`: two private named pasteboards over port 7303, eleven checks,
  `CLIPBOARD RESULT pass checks=11/11`. It runs after `-rd.selfTest`'s video RESULT, or alone with
  `-rd.clipboardSelfTest YES`. The deploy script does not gate on it yet.
- The macOS blocking line is checked once a second, only while a viewer is connected.

**Steps 5–7 (iOS).**

- The session's clipboard state is in `SessionClipboard.swift`, not `SessionModel.swift`.
- The "new clipboard" dot is the button switching from `clipboard` to `clipboard.fill`: an image-only toolbar
  item and the control row have no room for a badge.
- The cellular image setting offers No Images, 1 MB (default) and 8 MB.
- The first-time *Allow Paste* note is an alert on the hosts screen with a Settings button, not part of the panel.

**Simulator and this Mac.** On the iPhone Duo simulator the panel opens from the toolbar and from the laptop
row; the Paste button inside the popover pastes with no prompt (the demo session counts it). The agent was
deployed with `scripts/deploy-agent.sh`: video self-test and `CLIPBOARD RESULT pass checks=11/11`. One full
`swift test` run under load failed `ClipboardSessionTests.privateAndEmptyCopiesStayOnTheMac` with `.timedOut`;
it passes alone and on reruns (watch on CI).

**Device test, round 1 (owner).** Mac → phone works. Phone → Mac put the text on the Mac's clipboard, but the
owner expected it at the Mac's cursor, and iOS asked *Allow Paste?* even though the Paste button was used.
Changes:

- Paste now also presses ⌘V on the Mac once the Mac holds the copy (owner's choice). A panel switch, *Also Press
  ⌘V on the Mac* (on by default, `rd.clipboardPasteOnMac`), turns that off; it is a switch rather than a second
  button because the system Paste button's label can't be changed. No ⌘V in view-only sessions.
- The popover now has a solid background. iOS seems to distrust the Paste button on see-through glass and falls
  back to the prompt. This is not confirmed on a device yet. If the prompt stays, *Settings › Remote Desktop ›
  Paste from Other Apps › Allow* removes it.

**Device test, round 2 (owner).** Build 202612041320: Mac → phone and phone → Mac both work; Paste lands at the
Mac's cursor. M7 is done.
