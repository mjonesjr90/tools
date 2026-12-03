# M2 design: Control

Status: implemented (M2 done 2026-12-03; see §11–12). Scope: milestone M2 of [PLAN.md](PLAN.md). Builds on [M1-DESIGN.md](M1-DESIGN.md).

**Done when:** trackpad and direct-touch modes, clicks, drag, scroll and a hardware keyboard control the Mac from
the phone. `RemoteKeyboardView` and `RemoteTrackpadView` exist as standalone components and are used as an overlay.
The Mac agent has an Accessibility permission flow.

**Not in M2, but given a slot here:** local cursor drawing and pinch-zoom (M4), the Duo input deck (M5), display
switching (M6), iPad pointer lock and indirect pointer (M10). Pairing (M3) is unaffected, except that input is the
reason M3 matters: until then the agent still listens only when switched on.

Markers: **[V]** = verified against the Xcode 27.2 SDKs (macOS 27.2, iOS 27.2) by header or by type-checking a
Swift 6 snippet (§9). **[A]** = assumed; the step that first uses it confirms it.

## 1. Decisions at a glance

| Topic | Decision |
|---|---|
| Stream | One client-opened **bidirectional** stream, `StreamKind.input` (`0x03`, already reserved and already drained by an M1 agent). Client → agent: input events. Agent → client: cursor reports. |
| Encoding | **Binary**, one event per `Frame(kind: .input)`. JSON stays for the control plane only. |
| Reliability | Everything on the reliable stream in M2. Backlog is handled by **coalescing at the sender**, not by dropping on the wire. |
| Coordinates | Absolute positions are **normalized to the streamed display** (u16 × u16), never video pixels. Relative moves are in **Mac points**. The agent owns the cursor position. |
| Acceleration, click counts, momentum, key repeat, modifier latching | All computed **on the client**, in pure package code. The agent stays a thin, stateless-as-possible injector. |
| Keys | macOS virtual key codes on the wire. Modifiers are ordinary key events; there is no modifier mask on the wire. The agent tracks what is held and stamps `CGEventFlags` on everything it posts. |
| Cursor report | Agent → client on the input stream: display, normalized position, and the **sequence number of the last input it applied** (what M4's local cursor needs to predict without rubber-banding). |
| Injection | `CGEventSource(.hidSystemState)`, posted at `.cghidEventTap`, local-event suppression set to 0. |
| Test seam | A pure `InputInjector` turns wire events into `InjectedEvent` values. An `InputSink` posts them: `CGEventSink` in the Mac app, `RecordingInputSink` in tests. |
| Gestures | **Raw touches into a pure state machine**, not `UIGestureRecognizer`s. No recognition delay, and the whole thing runs in `swift test`. |
| New module | **`RDInput`** (pure logic). Wire types go in `RDProtocol`. UIKit/SwiftUI views and `CGEventSink` stay in the apps. |
| Protocol version | Stays `1`. Everything is additive: a feature flag `"input"`, two new control messages, one new stream kind. |
| Permission | `AXIsProcessTrusted()` to check (live, no relaunch **[A]**), `AXIsProcessTrustedWithOptions` to prompt, a manual-add fallback like M1's. Without it the session is **view-only** and the client says why. |

## 2. Wire protocol (`RDProtocol`)

### 2.1 Stream and framing

```
QUIC connection
├── control (bidi, client-opened)   JSON, as in M1  + inputStatus, videoFailed
├── video   (uni, agent-opened)     one per frame, as in M1
└── input   (bidi, client-opened)   [0x03] Frame(kind .input) Frame …      client → agent: events
                                           Frame(kind .input) Frame …      agent → client: cursor reports
```

- The client opens the input stream once, right after `helloAck`, and only if the agent's
  `capabilities.features` contains `"input"`. The client lists `"input"` too.
- The agent accepts **one** input stream per session, and only after the handshake is established (after
  authentication from M3 on). Anything else is drained and ignored, as today.
- Each event is its own `Frame` (5-byte header). A batch is several encoded frames in one `stream.send`. The
  frame length makes unknown event types skippable and lets an event grow fields later: **a reader ignores bytes
  after the fields it knows.** `FrameDecoder(maxPayloadSize: 1024)` on this stream.
- Why binary: a pointer move is 18 bytes on the wire instead of ~70 of JSON, with no allocation-heavy
  encode/decode on a path that runs at touch rate (60–120 Hz) on the main thread of the phone.
- Why a reliable stream and not datagrams: clicks, key transitions and scroll phases must not be lost or
  reordered, and they must stay ordered relative to moves (move, then press). One ordered stream gives that for
  free. Loss costs one retransmit for the events behind it; M1 measured 15–40 ms RTT, which is acceptable. If
  cellular proves otherwise, pointer moves and cursor reports can move to datagrams later without changing the
  event layouts: the sequence numbers below already make stale ones detectable.

### 2.2 Event layout

Every payload starts with `type: u8` and `seq: u32`. Integers are big-endian (`ByteWriter` / `ByteReader`).
Floats are `Float32` bit patterns; a decoder rejects non-finite values.

**Client → agent** (`seq` counts wire events from 1, assigned when the event is sent, after coalescing):

| Type | Event | Body | Notes |
|---|---|---|---|
| `0x01` | `moveRelative` | `dx: f32, dy: f32` | Mac points, +x right, +y down. Already accelerated. |
| `0x02` | `moveAbsolute` | `epoch: u8, x: u16, y: u16` | Position normalized over the streamed display: `0` = left/top edge, `65535` = right/bottom. `epoch` is the `VideoConfig.epoch` the client was showing. |
| `0x03` | `button` | `button: u8, down: u8, clickCount: u8` | `0` left, `1` right, `2` middle, `3+` other. Acts at the current cursor position. |
| `0x04` | `scroll` | `dx: f32, dy: f32, phase: u8, momentum: u8, flags: u8` | Deltas as `CGEvent` wants them (positive `dy` scrolls up). `phase`: 0 none, 1 began, 2 changed, 4 ended, 8 cancelled, 128 mayBegin. `momentum`: 0 none, 1 begin, 2 continue, 3 end. Both match `CGScrollPhase` / `CGMomentumScrollPhase` **[V]**. `flags` bit 0: line units (a mouse wheel, M10) instead of pixels. |
| `0x05` | `key` | `keyCode: u16, action: u8` | macOS virtual key code. `0` up, `1` down, `2` repeat. Modifier keys are sent the same way. |
| `0x06` | `text` | UTF-8, at most 256 bytes | Text with no key (emoji, dictation, a system-keyboard fallback). |
| `0x07` | `releaseAll` | — | Release every held key and button now. |

**Agent → client** (`seq` here is the **last client `seq` the agent has applied**):

| Type | Event | Body | Notes |
|---|---|---|---|
| `0x81` | `cursor` | `displayID: u32, x: u16, y: u16, flags: u8` | Position normalized over display `displayID`. `flags` bit 0: cursor visible. Bit 1: `displayID` is the streamed display. |
| `0x82` | reserved | | Cursor shape (M4). |

```swift
public enum InputEvent: Sendable, Equatable {            // RDProtocol/InputEvent.swift
    case moveRelative(dx: Float, dy: Float)
    case moveAbsolute(epoch: UInt8, x: UInt16, y: UInt16)
    case button(MouseButton, down: Bool, clickCount: UInt8)
    case scroll(dx: Float, dy: Float, phase: ScrollPhase, momentum: MomentumPhase, lineUnits: Bool)
    case key(KeyCode, KeyAction)
    case text(String)
    case releaseAll
}
public struct CursorReport: Sendable, Equatable { var ackSeq: UInt32; var displayID: UInt32; var x, y: UInt16; var visible, onStreamedDisplay: Bool }
public enum InputCodec {
    public static func encode(_ event: InputEvent, seq: UInt32) -> Frame
    public static func encode(_ report: CursorReport) -> Frame
    public static func decodeEvent(_ frame: Frame) throws -> (seq: UInt32, event: InputEvent)?   // nil = unknown type, skip
    public static func decodeReport(_ frame: Frame) throws -> CursorReport?
}
```

`KeyCode` is a `RawRepresentable` struct over `UInt16` with a static constant per `kVK_*` value. It lives in
`RDProtocol` because Carbon's `Events.h` does not exist on iOS; a macOS-only test compares every constant with
Carbon's **[V]** (121 `kVK_` names in the header).

### 2.3 Why these shapes

- **Normalized absolute coordinates.** The video is the whole display scaled to the client's box
  (`ScreenVideoSource.fit`), so a fraction of the picture is the same fraction of the display. The wire is then
  independent of the encode size, of Retina scale, of a mid-session resize (M5 pose change), and of pinch-zoom
  (M4): the client undoes its own viewport transform before sending. 16 bits is 0.05 pt on a 3008-pt display.
- **`epoch` on absolute moves.** In M6 the client can switch displays without reconnecting. A touch sent just
  before the switch must not land on the new display. The agent remembers which display each epoch showed and
  drops absolute moves for an epoch that is no longer current. In M2 the check always passes.
- **Relative moves in Mac points, agent-integrated.** The agent adds the delta to the real cursor position, so a
  mouse moved by hand on the Mac and the phone never disagree. The client never needs to know the display size
  to use the trackpad.
- **`seq` and `ackSeq`.** In M4 the client draws the cursor itself:
  `shown = reported position + sum of relative moves with seq > ackSeq`. That is exact prediction with no
  rubber-banding, and it is the only reason events are numbered on a reliable stream. M2 builds and tests the
  numbering; the picture still shows the Mac's own cursor (`showsCursor = true`), so nothing is drawn locally.
- **Click count from the client.** The client sees real finger timing; the agent sees it after network jitter.
  The agent just writes the count into the event.
- **Client-generated momentum and key repeat.** If the phone goes away, they stop by themselves. The agent has
  no timers that could keep scrolling or typing. A touch that should stop momentum needs no extra message.
- **No modifier mask.** Latching is a keyboard-UI idea; on the wire a latched Cmd is Cmd down, key down, key up,
  Cmd up. One source of truth (the key events on an ordered stream) means the mask could only ever disagree.

### 2.4 Ordering and coalescing

`InputOutbox` (pure, in `RDInput`) sits between the UI and the stream:

```swift
public struct InputOutbox: Sendable {
    public mutating func enqueue(_ event: InputEvent)
    public mutating func drain() -> [(seq: UInt32, event: InputEvent)]     // assigns seq here
}
```

- `enqueue` merges only into the **tail**, so order across different kinds is never changed:
  `moveRelative` + `moveRelative` → summed; `moveAbsolute` + `moveAbsolute` (same epoch) → the newer;
  `scroll` + `scroll` with the same phase `changed` (or the same momentum `continue`) → summed. Nothing else merges.
- The sender task loops `drain → one stream.send`. While a send is waiting on the network, new events pile up in
  the outbox and merge. There is no timer: an idle link sends each event at once, a slow link sends fewer, larger moves.
- `ClientSession.sendInput(_:)` is `nonisolated` and synchronous (it yields into an `AsyncStream` the sender
  task reads), so touch handlers on the main actor never await.
- Cursor reports on the agent are latest-wins by the same rule.

### 2.5 Control-plane additions (JSON)

| Message | Direction | Fields | When |
|---|---|---|---|
| `inputStatus` | agent → client | `enabled: Bool`, `reason: String?` (`accessibilityDenied`, `disabled`), `secureInput: Bool?`, `locked: Bool?`, `doubleClickMs: Int?` | After `helloAck` when both sides list `"input"`, and whenever any field changes. |
| `videoFailed` | agent → client | `code` (`permissionDenied`, `displayNotFound`, `encoderFailed`, `noSource`; string-backed like `Reject.Code`), `message` | Instead of `videoConfig` when the source cannot start (M1 follow-up, §7.1). |

Both are ignored by an M1 peer (`.unknown`). `ClientHandshake` gains `videoFailed` handling
(`awaitingConfig → ready`, action `.videoFailed`); `AgentHandshake.videoFailed(_:)` returns the `send` action.

## 3. Mac injection

### 3.1 Layers

```
input stream ─► InputCodec ─► InputInjector (pure, RDInput) ─► [InjectedEvent] ─► InputSink.post
                                   ▲ display layout, cursor                         ├─ CGEventSink (Mac app)
                                   └────────────── InputSink ───────────────────────┘─ RecordingInputSink (tests)
```

```swift
public enum InjectedEvent: Sendable, Equatable {                 // exactly what one CGEvent needs
    case mouse(MouseEventKind, at: CGPoint, button: MouseButton, clickCount: Int, deltaX: Int, deltaY: Int, flags: ModifierFlags)
    case key(KeyCode, down: Bool, isRepeat: Bool, flags: ModifierFlags)
    case scroll(dx: Double, dy: Double, phase: ScrollPhase, momentum: MomentumPhase, lineUnits: Bool, flags: ModifierFlags)
    case text(String)
}
public protocol InputSink: Sendable {
    func post(_ event: InjectedEvent)                 // synchronous, never blocks
    func cursorLocation() -> CGPoint?                 // global display points, origin top-left of the main display
    func displayLayout() -> DisplayLayout             // [DisplayInfo(id, bounds in global points)]
    var status: InputStatus { get }                   // enabled / reason / secureInput / locked
}
public struct InputInjector: Sendable {
    public mutating func handle(_ event: InputEvent, context: InjectionContext) -> [InjectedEvent]
    public mutating func releaseAll() -> [InjectedEvent]
    public var hasHeldInput: Bool { get }
}
```

`InjectionContext` carries the display layout, the streamed display and its epoch, the real cursor location and
a timestamp. `AgentSession` gets `inputSink: (any InputSink)?`; with `nil` it does not advertise `"input"`.
An `InputReceiver` (final class in `RDSession`, owned by the session) reads the stream on its own task, runs
the injector and calls the sink. It never hops through the `AgentSession` actor, so a keyframe send or a slow
`startVideo` cannot delay a click.

### 3.2 Creating and posting events (`CGEventSink`, Mac app)

| Topic | Decision |
|---|---|
| Source | One `CGEventSource(stateID: .hidSystemState)` **[V]** for the app's lifetime. Events then look like hardware: they combine with the real keyboard's state and reach everything a real device reaches. |
| Tap | `event.post(tap: .cghidEventTap)` **[V]**. |
| Suppression | `source.localEventsSuppressionInterval = 0` **[V]** (API). By default posting suppresses the Mac's own mouse and keyboard for 0.25 s, which makes the local trackpad stutter while someone is connected **[A]**. |
| Tag | `source.userData = 0x5244` **[V]** so a later event tap (M4 cursor, M7) can tell our events from the user's. |
| Mouse | `CGEvent(mouseEventSource:mouseType:mouseCursorPosition:mouseButton:)` **[V]**. Posting a move at a position moves the cursor; `CGWarpMouseCursorPosition` is not used. `.mouseEventClickState` on down and up, `.mouseEventDeltaX/Y` on moves and drags, `.mouseEventButtonNumber` for other buttons **[V]**. |
| Keys | `CGEvent(keyboardEventSource:virtualKey:keyDown:)` **[V]**, `.keyboardEventAutorepeat = 1` for repeats **[V]**. A modifier key code yields a `flagsChanged` event **[A]**; if not, set `event.type`. |
| Flags | `event.flags` is set explicitly on every event from the injector's held-modifier set: `.maskShift`, `.maskControl`, `.maskAlternate`, `.maskCommand`, `.maskAlphaShift`, `.maskSecondaryFn`; `.maskNumericPad` for keypad and arrow codes **[V]**. |
| Scroll | `CGEvent(scrollWheelEvent2Source:units: .pixel, wheelCount: 2, wheel1: dy, wheel2: dx, wheel3: 0)` **[V]**, then `.scrollWheelEventIsContinuous = 1`, `.scrollWheelEventScrollPhase`, `.scrollWheelEventMomentumPhase`, `.scrollWheelEventPointDeltaAxis1/2` **[V]** (fields exist; that AppKit honours synthetic phases is **[A]**). `.line` units with no phase when `lineUnits` is set. |
| Text | Key down + up with virtual key 0 and `keyboardSetUnicodeString` **[V]**, at most 20 UTF-16 units per event **[A]**; longer text is split. |
| Thread | A serial queue owned by the sink. `post` is synchronous on it. |

### 3.3 Coordinates

CGEvent positions are **global display points**: origin at the top-left of the main display, y down, other
displays at their arrangement offsets. `CGDisplayBounds(id)` returns a display's rectangle in that space **[V]**.
Pixels and Retina scale never appear.

```swift
public struct DisplayInfo: Sendable, Equatable { public var id: UInt32; public var bounds: CGRect }
public struct DisplayLayout: Sendable, Equatable {
    public var displays: [DisplayInfo]
    public func point(normalizedX: UInt16, y: UInt16, on display: UInt32) -> CGPoint?
    public func normalized(_ point: CGPoint) -> (display: UInt32, x: UInt16, y: UInt16)?   // the display containing it
    public func clamp(_ point: CGPoint, to display: UInt32?) -> CGPoint                    // nil = union of all
}
```

- **Absolute:** `p = bounds.origin + (x / 65535 · width, y / 65535 · height)`, clamped half a point inside the
  bounds so an edge tap cannot land on a neighbouring display.
- **Relative:** `p = clamp(cursor + (dx, dy))`. The injector keeps its own cursor value and re-reads the real one
  from the sink only when it has not injected a move for 100 ms. Reading it after every event would lose deltas,
  because a posted move is applied asynchronously. Positions stay fractional; the integer delta fields carry
  their rounding remainder forward.
- **Confinement:** in M2 relative motion is clamped to the **streamed display**, because that is all the user can
  see. M6 relaxes this to the union and lets the view follow the cursor (`cursor.displayID` already says where it is).
- The app rebuilds `DisplayLayout` from `CGGetActiveDisplayList` + `CGDisplayBounds` on
  `CGDisplayRegisterReconfigurationCallback` **[V]**.
- **Client side** (`ViewportMapping`, pure, `RDInput`): view point → picture rectangle → normalized, and back.

```swift
public struct ViewportMapping: Sendable, Equatable {
    public var videoSize: CGSize, viewSize: CGSize
    public var zoom: CGFloat = 1, center: CGPoint = CGPoint(x: 0.5, y: 0.5)   // M4 sets these; M2 leaves the defaults
    public var pictureRect: CGRect { get }                    // aspect-fit, same as .resizeAspect / AVMakeRect [V]
    public func normalized(fromView point: CGPoint) -> (x: UInt16, y: UInt16)?   // nil outside the picture
    public func viewPoint(x: UInt16, y: UInt16) -> CGPoint    // where M4 draws the cursor
}
```

`AVSampleBufferDisplayLayer` has no `videoRect` property (only `AVPlayerLayer` does) **[V]**, hence the computed rectangle.

### 3.4 Buttons, clicks, drags

The injector tracks held buttons. A move while a button is held becomes `leftMouseDragged` /
`rightMouseDragged` / `otherMouseDragged` instead of `mouseMoved`. Down and up use the wire `clickCount`
unchanged (1 for a drag start). A second down for a button already held, or an up for one not held, is dropped.

`ClickCounter` (client, pure): the count goes up when a click starts within `doubleClickMs` (500 by default,
replaced by the agent's `NSEvent.doubleClickInterval` **[V]** from `inputStatus`) of the previous one and within
8 Mac points of it; otherwise it resets to 1. Capped at 3.

### 3.5 Modifiers and stuck keys

The injector holds a set of pressed key codes; the modifier flags are derived from it. `releaseAll()` returns an
up event for every held key and button (keys first, modifiers last) and clears the set. It runs when:

1. the client sends `releaseAll` (app going to the background, input mode switch, keyboard overlay hidden);
2. the input stream or the session ends for any reason, before `run()` returns;
3. `inputStatus.enabled` turns false;
4. **watchdog:** something is held and no control ping has arrived for 3 s (pings are 1 Hz). This covers a phone
   that vanished mid-press before QUIC notices.

A duplicate key down for a held key is posted as a repeat; an up for a key that is not held is dropped. The
agent never generates repeats (macOS does not auto-repeat posted key downs **[A]**).

### 3.6 Accessibility permission

Posting events needs the Accessibility grant (System Settings › Privacy & Security › Accessibility). Without it
posts are silently discarded, so the agent must know and say so.

```swift
@MainActor enum AccessibilityPermission {                    // Apps/MacAgent/MacAgent/AccessibilityPermission.swift
    static var isGranted: Bool { AXIsProcessTrusted() }
    static func request()        // AXIsProcessTrustedWithOptions(["AXTrustedCheckOptionPrompt": true]); else openSettings()
    static func openSettings()   // x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility  [A]
    static func revealApp()      // NSWorkspace.activateFileViewerSelecting([Bundle.main.bundleURL])
}
```

- In Swift 6 the constant `kAXTrustedCheckOptionPrompt` is rejected as shared mutable state **[V]**; use its
  string value `"AXTrustedCheckOptionPrompt"`.
- **Flow.** The menu gets a Permissions section listing Screen Recording and Accessibility, each with a tick or
  a "Grant…" button. "Grant Accessibility…" calls `request()`: the system alert offers to open System Settings
  and should add the agent to the list switched off **[A]**. Because Screen Recording did not list the agent in
  M1, the same fallback is built in from the start: "Show Agent in Finder" reveals `~/Applications/MacAgent.app`
  so it can be added with **+** or dragged into the list.
- **No relaunch.** The agent polls `isGranted` once a second while it is listening. The grant applies to a
  running process **[A]**, so the status flips, `inputStatus(enabled: true)` goes to the client, and control
  starts working mid-session. Revoking it is seen the same way and triggers `releaseAll`.
- **Stable identity.** Like Screen Recording, the grant is tied to the bundle ID and signing identity, so
  rebuilding with the team certificate keeps it **[A]**. A grant that shows as on but reads as off after a
  signing change is fixed with `tccutil reset Accessibility com.malcomjones.remotedesktop.agent`; the README says so.
- **View-only.** With the permission missing, video still runs. The client shows "View only: allow Accessibility
  for Remote Desktop Agent on the Mac" and keeps its input UI disabled.
- No entitlement or Info.plist key is needed. The agent is already unsandboxed with the hardened runtime **[V]** (project settings).

### 3.7 Secure input and the lock screen (PLAN §6)

- `IsSecureEventInputEnabled()` **[V]** is true while a password field has focus. It stops other processes from
  *reading* keystrokes; posted events should still be delivered **[A]**. The agent polls it at 1 Hz and reports
  `secureInput`; the client shows a small lock badge. No behaviour changes.
- **Lock screen.** The agent runs in the user's session, which still exists when the screen is locked. Whether
  HID-tap posts reach the lock screen's password field, and whether ScreenCaptureKit shows it, is **[A]** and is
  step 19's spike. `locked` comes from `CGSessionCopyCurrentDictionary()` **[V]**, key
  `CGSSessionScreenIsLocked` **[A]** (undocumented).
- After a reboot there is no user session and no agent. Out of scope until M11.
- Logging: the agent logs input **counts** only, never key codes or text (PLAN §4).

## 4. iOS input

### 4.1 What lives where

| Package, `RDInput` (pure, `swift test`) | iOS app, `Apps/iOS/RemoteDesktop/Input/` |
|---|---|
| `TrackpadInterpreter`, `DirectTouchInterpreter` (touch samples → `InputEvent`) | `TouchSurfaceView` (a `UIView` forwarding raw touches) |
| `PointerAcceleration`, `MomentumScroller`, `ClickCounter` | `RemoteTrackpadView`, `DirectTouchView` (SwiftUI wrappers) |
| `HIDKeyMap` (USB HID usage → `KeyCode`), `KeyRepeater` | `KeyCaptureView` (first responder, `pressesBegan`) |
| `KeyboardLayout` (rows of `KeySpec`), `KeyboardState` (latching, chords) | `RemoteKeyboardView`, `KeyCapView` (drawing, haptics) |
| `ViewportMapping`, `InputOutbox`, `InputInjector`, `DisplayLayout` | `RemoteScreenView`, `InputDeckView`, `SessionView` |

Rule: a view owns touches, drawing, haptics and a display-link tick. Every decision about what a touch or key
*means* is in the package.

### 4.2 Touches: raw samples, not gesture recognizers

```swift
public struct TouchSample: Sendable, Equatable { public var id: Int; public var location: CGPoint; public var time: TimeInterval }
public struct TrackpadInterpreter: Sendable {
    public init(configuration: TrackpadConfiguration = .init())
    public mutating func began(_ touches: [TouchSample]) -> [TrackpadOutput]
    public mutating func moved(_ touches: [TouchSample]) -> [TrackpadOutput]
    public mutating func ended(_ touches: [TouchSample]) -> [TrackpadOutput]
    public mutating func cancelled(time: TimeInterval) -> [TrackpadOutput]
    public mutating func tick(time: TimeInterval) -> [TrackpadOutput]      // long-press, drag grace, momentum
    public var needsTicks: Bool { get }
}
public enum TrackpadOutput: Sendable, Equatable { case input(InputEvent), haptic(HapticKind) }
```

`UIGestureRecognizer`s are not used for the trackpad: tap versus double-tap needs a require-to-fail delay of
about 300 ms on every click, tap-and-a-half does not map onto the stock recognizers, and none of it is testable
without a device. `TouchSurfaceView` overrides `touchesBegan/Moved/Ended/Cancelled`, uses the newest of
`event.coalescedTouches(for:)` **[V]**, and runs a `UIUpdateLink` **[V]** only while `needsTicks`.

**Trackpad mode** (default on iPhone). Defaults in `TrackpadConfiguration`, all tunable:

| Gesture | Result | Rule |
|---|---|---|
| One finger moves | `moveRelative` | After 3 pt of slop. Delta × `PointerAcceleration.gain(speed)`. |
| Tap | Left click | Down and up within 250 ms and 6 pt. Sent at lift, with no wait for a possible second tap. |
| Double tap | Double click | The second tap is a click with `clickCount` 2. |
| Tap-and-a-half | Drag | A touch within 250 ms of a tap that then moves past slop, or stays 250 ms: button down (count 1), moves drag, lift releases after a 300 ms grace so the finger can be repositioned. |
| Hold still 400 ms | Drag | Button down plus a haptic, then as above without the grace. |
| Two-finger tap | Right click | Both down and up within 250 ms and slop. |
| Two-finger pan | `scroll` | Phases began / changed / ended, then momentum from `MomentumScroller`. Any new touch ends momentum. Natural direction by default. |
| Pinch, three fingers | Reserved | M4 local zoom; M5 three-finger drag and Mission Control swipes. Outputs will be added to `TrackpadOutput`. |

The first click of a tap-and-a-half has already been sent when the drag starts. That is the price of zero click
latency and is harmless in practice (click, then press-drag).

**Acceleration.** `gain(speed) = sensitivity · min(4.0, 0.75 + 1.6 · (speed / 400)^1.4)`, speed in finger points
per second, smoothed over three samples. Slow motion is slightly under 1:1 for precision; a quick swipe across a
phone-width surface crosses a 1512-pt display. The constants are a starting point to tune on the device; tests
pin the shape (monotonic, bounded, symmetric), not the numbers.

**Momentum.** Release velocity from the last 100 ms of samples; exponential decay with UIScrollView's normal rate
(×0.998 per ms); stops under 20 pt/s. Emitted from `tick` as `momentum` begin / continue / end.

**Direct-touch mode.** `DirectTouchInterpreter` takes the same samples plus a `ViewportMapping`:

| Gesture | Result |
|---|---|
| Tap | `moveAbsolute` to the point, then left click (double tap → `clickCount` 2). |
| One-finger pan | `moveAbsolute` to the start point, then `scroll` with momentum (content follows the finger). |
| Long press 400 ms, then move | Left drag from the press point. |
| Long press, lift without moving | Right click. |
| Two-finger tap / pan | Right click / scroll, as in trackpad mode. |

Touches outside the picture rectangle are ignored. Hover is not possible in this mode; that is what trackpad mode is for.

### 4.3 Hardware keyboard

`KeyCaptureView` wraps a `UIView` that is first responder for the whole session screen and overrides
`pressesBegan/Ended/Cancelled` **[V]**. For each `UIPress` with a `key`:
`HIDKeyMap.keyCode(hidUsage: UInt16(key.keyCode.rawValue))` → `.key(code, .down / .up)`.
`UIKeyboardHIDUsage` raw values are USB HID usages (`A = 0x04`, `LeftGUI = 0xE3`) **[V]**. Handled presses are
not passed to `super`.

- Modifier keys arrive as their own presses **[A]** and are forwarded like any key, so Cmd-C is four events.
- iOS never repeats a `UIPress`; `KeyRepeater` (pure, tick-driven: 375 ms delay, then every 50 ms, newest
  non-modifier key only) produces `.repeat` events for hardware and on-screen keys alike.
- `pressesCancelled`, losing first responder and `scenePhase != .active` all send `releaseAll`.
- **Cmd shortcuts.** Combinations iOS keeps for itself never reach the app: Cmd-Tab, Cmd-Space, Cmd-H, Globe
  combinations **[A]**. Everything else arrives as presses as long as nothing in the responder chain claims it,
  so the session screen declares **no** `.keyboardShortcut`s or menu commands. If a system command still wins
  (for example copy/paste), a `UIKeyCommand` with `wantsPriorityOverSystemBehavior = true` **[V]** takes it back.
  For the unreachable ones the toolbar has a **Shortcuts** menu (Cmd-Tab, Cmd-Space, Mission Control, Cmd-Q…)
  built on `KeyChord.events(modifiers:key:)`, and the on-screen keyboard can type any chord.
- SwiftUI's `onKeyPress` is not used: it has no HID key codes and no reliable key-up **[A]**.
- Caps Lock is forwarded as a key; whether a posted Caps Lock toggles the Mac's state is **[A]** (§7).

### 4.4 The components

```swift
struct RemoteTrackpadView: View {     // Input/RemoteTrackpadView.swift
    init(configuration: TrackpadConfiguration = .init(), isEnabled: Bool = true, onInput: @escaping (InputEvent) -> Void)
}
struct RemoteKeyboardView: View {     // Input/RemoteKeyboardView.swift
    init(layout: KeyboardLayout = .macANSI, isEnabled: Bool = true, onInput: @escaping (InputEvent) -> Void)
}
```

Both depend only on `RDProtocol` and `RDInput`: no `SessionModel`, no session types. They take whatever size
they are given. That is what lets M5 put the same two views in the Duo input deck and M10 in a docked iPad deck.

**`RemoteTrackpadView`**: a `TouchSurfaceView` driving a `TrackpadInterpreter`. Transparent by default (it sits
over the video); a `.trackpadStyle(.surface)` variant draws a rounded pad for the deck. Haptics through
`UIImpactFeedbackGenerator(style:view:)` **[V]**.

**`RemoteKeyboardView`**: draws `KeyboardLayout.macANSI`, the MacBook layout: a function row (Esc, F1–F12), number
row, three letter rows, and a bottom row of fn, Control, Option, Command, Space, Command, Option and the
inverted-T arrows. Key widths are in units, so it scales to its container; the function row collapses when the
height is short. `.compact` (Esc, Tab, modifiers, arrows) is defined now for M5's book pose.
- One multi-touch `TouchSurfaceView` under the key caps hit-tests touches against the layout, so chords work and
  a finger sliding off a key releases it.
- `KeyboardState` (pure): `mutating func press(_ key: KeySpec.ID, touch: Int, time:)` / `release(touch:time:)` /
  `tick(time:)` → `[KeyboardOutput]`. Modifiers: **tap** latches for the next non-modifier key (sent as modifier
  down, key down, key up, modifier up); **double-tap** locks until tapped again; **hold** with another finger on
  a key is a plain chord. Latched and locked states are published for the key caps to show.
- Repeats come from `KeyRepeater`. Haptic on key down.
- Labels are US ANSI. Key codes are positional, so the characters typed are whatever the Mac's active layout says.

### 4.5 Overlay in `SessionView`

```
SessionView (NavigationStack + toolbar)
└── RemoteScreenView                         ← M5: ArrangementView secondary
    ├── KeyCaptureView                         (hardware keyboard; no visible content)
    ├── VideoDisplayView
    ├── RemoteTrackpadView  or  DirectTouchView  (transparent, exactly over the video; chosen by inputMode)
    └── (M4) cursor layer, positioned with ViewportMapping.viewPoint
└── .overlay(alignment: .bottom) { InputDeckView }   ← M5: ArrangementView primary
        └── RemoteKeyboardView on .ultraThinMaterial, shown by the toolbar's Keyboard toggle
```

- In trackpad mode the **whole picture is the trackpad**; there is no separate pad in the M2 overlay. When the
  keyboard is up it covers the lower part of the picture and the rest remains the trackpad.
- Toolbar additions: input mode (trackpad / direct), Keyboard toggle, Shortcuts menu. All are system toolbar
  items with `Label`s, per PLAN §2.5.
- `SessionModel` gains `inputMode` (persisted; trackpad by default), `inputStatus`, `cursor: CursorReport?`
  (unused until M4), `viewport: ViewportMapping` (updated from `VideoConfig` and `onGeometryChange` **[V]**), and
  `func send(_ event: InputEvent)`, which calls `ClientSession.sendInput`. `didEnterBackground` sends
  `releaseAll` before disconnecting.
- `StatsOverlay` adds one line: input events sent and the last `ackSeq` lag.

### 4.6 Slots for later milestones

| Milestone | What it adds, and why nothing here changes |
|---|---|
| M4 | Cursor layer drawn at `viewport.viewPoint(report) + unacked deltas`; `showsCursor = false`; cursor shape as message `0x82`; pinch sets `ViewportMapping.zoom/center`. The interpreters and the wire are untouched. The shape cannot come from `NSCursor.currentSystem`, which is deprecated in favour of ScreenCaptureKit **[V]**. |
| M5 | `ArrangementView { InputDeckView } secondary: { RemoteScreenView }`. `InputDeckView` adds a `RemoteTrackpadView(.surface)` under the keyboard. Three-finger gestures are new `TrackpadInterpreter` outputs. |
| M6 | A display list control message; `StartVideo.displayID` already exists; `moveAbsolute.epoch` and `cursor.displayID` already carry the display. Confinement becomes a setting. |
| M10 | `UIHoverGestureRecognizer`, `UIPanGestureRecognizer.allowedScrollTypesMask`, `UITouch.TouchType.indirectPointer`, `prefersPointerLocked` **[V]** feed the same `InputEvent`s (`moveRelative` under pointer lock, `scroll` with `lineUnits` for a wheel, buttons from `buttonMask`). |

## 5. Testing

### 5.1 Unit tests (`swift test`)

| Target | Tests |
|---|---|
| `RDProtocolTests` | `InputCodecTests`: round-trip of every event and of `CursorReport`; exact bytes for one of each; unknown type → `nil`; extra trailing bytes ignored; truncated body throws; non-finite float rejected; oversize text rejected. `InputFuzzTests`: random bytes never trap. `KeyCodeTests` (macOS): every constant equals Carbon's `kVK_*`. `ControlMessageTests`: `inputStatus`, `videoFailed`. `HandshakeTests`: `videoFailed` transitions on both sides. |
| `RDInputTests` | `InputOutboxTests`: merge rules, order kept across kinds, contiguous `seq`. `DisplayLayoutTests`: normalized ↔ global on one display, on a secondary display at a negative origin, edge clamping. `ViewportMappingTests`: letterbox and pillarbox, outside → `nil`, zoom/center round-trip. `InputInjectorTests`: move vs drag by held button; relative integration and clamping; cursor re-sync after 100 ms idle; delta remainder carry; click count passthrough; duplicate down / stray up dropped; flags from held modifiers on key, mouse and scroll events; stale-epoch absolute move dropped; `releaseAll` order and idempotence. |
| `RDInputTests` | `TrackpadInterpreterTests`, scripted timelines: slop, tap, double tap, tap-and-a-half drag with lift grace, hold-to-drag, two-finger tap, scroll phases, momentum then touch cancels it, `cancelled` releases the button. `DirectTouchInterpreterTests`. `PointerAccelerationTests`, `MomentumScrollerTests`, `ClickCounterTests`. `HIDKeyMapTests`: every mapped usage, no duplicate targets. `KeyRepeaterTests`. `KeyboardStateTests`: latch, lock, chord, slide-off release. `KeyboardLayoutTests`: unique IDs, every key has a code, row widths equal. |
| `RDSessionTests` | `InputSessionTests` over `InMemoryTransport` with `RecordingInputSink`: events arrive in order; cursor reports carry the right `ackSeq`; no input stream when the agent lacks `"input"`; an input stream before `hello` is ignored; client `stop`, a dropped connection and the ping watchdog each produce the releases; `inputStatus` reaches the client and changes are re-sent. `QUICSessionTests`: one loopback QUIC case with 1,000 events. `HandshakeSessionTests`: failing source → client gets `videoFailed` and is `ready` within the timeout; pings are answered while a slow `start` is running (§7). |

### 5.2 Loopback checks (Mac only)

1. **Recorded** (`LoopbackSelfTest`, existing harness, runs unattended): agent with `RecordingInputSink`, the real
   QUIC transport and `ClientSession`; a scripted trackpad timeline goes through `TrackpadInterpreter`; the log
   lists the recorded `InjectedEvent`s and the round-trip time from `sendInput` to the matching `ackSeq`.
2. **Real** (`-rd.inputSelfTest real`, needs the Accessibility grant, run by hand): the same path with
   `CGEventSink`. It moves the cursor around a 100-pt square and reads it back with `CGEvent(source: nil)?.location`
   **[V]**, presses and releases Shift and checks `CGEventSource.flagsState(.hidSystemState)` **[V]**, then restores
   the cursor. This is the one automated check of real posting.
3. **Simulator:** the iOS Simulator against the agent on the same Mac, as in M1. "Connect Hardware Keyboard" lets
   the Mac's keyboard exercise `KeyCaptureView`.

### 5.3 Device acceptance

On the iPhone over Tailscale: move, click, double-click a word, drag a window, drag-select text, right-click,
scroll Safari and Finder with momentum, type in TextEdit from the on-screen keyboard with Cmd-A/C/V and
Shift-arrows, the same from a Bluetooth keyboard, Cmd-Tab from the Shortcuts menu, switch to direct touch and
repeat. Kill the app while holding a key: the Mac releases it within 3 s. Input-to-photon stays within one video
latency of M1's numbers.

## 6. Risks for M2

| Risk | Mitigation |
|---|---|
| **Stuck keys or a held button** after a drop or a crash on the phone. | The four `releaseAll` triggers in §3.5, each with a test. Repeats and momentum are client-generated. |
| **No authentication yet**, and the agent can now type. | Unchanged M1 rule: listening is off at launch and says so. The menu also gets "Allow control" (on by default) so video-only is one click. M3 follows directly. |
| **Synthetic phased scroll events** behave differently across apps (rubber-banding, ignored momentum). | `rd.scrollPhases` default; when off the sink posts plain pixel deltas with no phase. Acceptance covers Safari, Finder, Xcode and Terminal. |
| **The Accessibility list does not show the agent**, as with Screen Recording in M1. | The manual-add fallback is in the first version of the flow. |
| **Local-event suppression** makes the Mac's own trackpad stutter during a session. | Suppression interval 0; check in the first real loopback run. |
| **Cursor reports and input queue behind video** on a slow link. | Input and video go in opposite directions, so only cursor reports compete with frames. They are latest-wins, and can move to datagrams in M4 if the cursor visibly lags. |
| **iOS keeps some Cmd shortcuts.** | Shortcuts menu and the on-screen keyboard. Accepted. |
| **Trackpad feel** (acceleration, tap timing) is subjective. | All constants in `TrackpadConfiguration`; a debug sheet edits them live in step 17. |
| **Touch handling on the main thread next to video display.** | Interpreters are allocation-light value types; `sendInput` never awaits; only the newest coalesced touch is used. |
| **Caps Lock and non-US layouts.** | Known limits for M2: Caps Lock may not toggle, and key labels assume US ANSI. Noted in the README. |
| **Lock screen or secure fields reject posted keys.** | Step 19 spike; result recorded in §11. Not a blocker for M2's done-when. |
| **`hidSystemState` + HID tap** misbehaves (wrong flags, events not delivered to some apps). | The sink takes the state ID and tap from two defaults (`rd.eventSourceState`, `rd.eventTap`), so `combinedSessionState` / `cgSessionEventTap` is a setting, not a rewrite. |

## 7. M1 follow-ups folded in

### 7.1 Client stuck when video cannot start

Today `AgentSession.startVideo` catches the error, calls `handshake.videoFailed()` and tells only its own event
stream. The client is left in `awaitingConfig`; by the code its 5 s timeout should end the session with a
generic "didn't answer in time", while M1 testing saw it wait indefinitely. Either way the user never learns why.

Fix: the `videoFailed` control message (§2.5). The agent maps `ScreenVideoSource.Failure.permissionDenied` →
`permissionDenied` and so on. `ClientHandshake` goes back to `ready` and emits `.videoFailed`; `ClientSession`
adds `Event.videoFailed(VideoFailed)`; `SessionModel` shows "The Mac can't share its screen: allow Screen
Recording for Remote Desktop Agent" with a Retry button (`requestVideo`). The session stays connected, so a
retry needs no reconnect, and input (if granted) keeps working. A test pins the timeout path too.

### 7.2 Inflated RTT for the first seconds

Cause, from the code: the agent reads control messages in one loop and **awaits `startVideo` inside it**
(`handle → perform → startVideo → source.start`, which waits for `SCShareableContent` and `startCapture`). Pings
that arrive meanwhile are answered late, and their `receivedAt` is stamped late, so the first RTT samples are
hundreds of milliseconds and the smoothed value takes seconds to recover.

Fix: (1) `startVideo` runs in its own task; the handshake already has the `startingVideo` state for exactly
this, and `videoStarted` / `videoFailed` are applied when it finishes. Pings are then answered immediately.
(2) `ClockOffsetEstimator` seeds its smoothed RTT with the minimum of the first three samples instead of the
first one. Both are a few lines and are done in step 3, because input latency numbers are meaningless on top of
a wrong RTT.

## 8. Implementation steps

Paths are relative to `tools/remote-desktop/`. `Kit/` = `Packages/RemoteDesktopKit/`, `Agent/` =
`Apps/MacAgent/MacAgent/`, `iOS/` = `Apps/iOS/RemoteDesktop/`. Both Xcode projects use synchronized folders, so
new files need no project edits. Each step leaves `swift test` green.

**Split:** steps 1–9 and 11 are package work (architect). Steps 10, 12 and 13–19 are app work. The app
engineer can start step 13 as soon as step 1 has merged (it only needs `InputEvent`), and steps 14–16 as soon
as steps 5–7 have; until step 9 lands, the components are exercised in previews with a logging `onInput`.

| # | Tag | Step | Files |
|---|---|---|---|
| 1 | [package] | `InputEvent`, `CursorReport`, `MouseButton`, `ScrollPhase`, `MomentumPhase`, `KeyAction`, `KeyCode` (+ all `kVK_` constants), `InputCodec`. | `Kit/Sources/RDProtocol/InputEvent.swift`, `KeyCode.swift`, `InputCodec.swift`; `Kit/Tests/RDProtocolTests/InputCodecTests.swift`, `InputFuzzTests.swift`, `KeyCodeTests.swift` |
| 2 | [package] | `inputStatus` and `videoFailed` control messages; handshake transitions for `videoFailed`. | `Kit/Sources/RDProtocol/ControlMessage.swift`, `ControlCodec.swift`, `Handshake.swift`; `Kit/Tests/RDProtocolTests/ControlMessageTests.swift`, `HandshakeTests.swift` |
| 3 | [package] | M1 follow-ups (§7): `startVideo` off the control loop, `videoFailed` sent and surfaced as `ClientSession.Event.videoFailed`, estimator seeding. | `Kit/Sources/RDSession/AgentSession.swift`, `ClientSession.swift`, `ClockOffset.swift`; `Kit/Tests/RDSessionTests/HandshakeSessionTests.swift`, `ClockOffsetTests.swift` |
| 4 | [package] | New `RDInput` target (depends on `RDProtocol`) and test target; `RDSession` depends on it. `DisplayLayout`, `ViewportMapping`, `InputOutbox`, `ModifierFlags`. | `Kit/Package.swift`; `Kit/Sources/RDInput/DisplayLayout.swift`, `ViewportMapping.swift`, `InputOutbox.swift`, `ModifierFlags.swift`; `Kit/Tests/RDInputTests/` |
| 5 | [package] | `PointerAcceleration`, `MomentumScroller`, `ClickCounter`, `TouchSample`, `TrackpadConfiguration`, `TrackpadInterpreter`. | `Kit/Sources/RDInput/PointerAcceleration.swift`, `MomentumScroller.swift`, `ClickCounter.swift`, `TrackpadInterpreter.swift`; tests alongside |
| 6 | [package] | `DirectTouchInterpreter`. | `Kit/Sources/RDInput/DirectTouchInterpreter.swift`; test |
| 7 | [package] | `HIDKeyMap`, `KeyRepeater`, `KeyChord`, `KeyboardLayout` (`.macANSI`, `.compact`), `KeyboardState`. | `Kit/Sources/RDInput/HIDKeyMap.swift`, `KeyRepeater.swift`, `KeyChord.swift`, `KeyboardLayout.swift`, `KeyboardState.swift`; tests alongside |
| 8 | [package] | `InjectedEvent`, `InputSink`, `InputStatus`, `InputInjector`, `RecordingInputSink` (in the library, so the app's self-test can use it). | `Kit/Sources/RDInput/InjectedEvent.swift`, `InputSink.swift`, `InputInjector.swift`, `RecordingInputSink.swift`; `Kit/Tests/RDInputTests/InputInjectorTests.swift` |
| 9 | [package] | Input in the sessions: `AgentSession(inputSink:)`, `InputReceiver`, cursor reports, `inputStatus`, the four release triggers; `ClientSession.sendInput`, `cursorReports`, `inputStatus`. | `Kit/Sources/RDSession/AgentSession.swift`, `InputReceiver.swift`, `ClientSession.swift`; `Kit/Tests/RDSessionTests/InputSessionTests.swift`, `QUICSessionTests.swift`, `Support.swift` |
| 10 | [mac-app] | `AccessibilityPermission`; Permissions section in the menu (both permissions, reveal-in-Finder fallback); 1 Hz status polling; "Allow control" toggle. | `Agent/AccessibilityPermission.swift`, `AgentModel.swift`, `MacAgentApp.swift`, `AgentController.swift` |
| 11 | [mac-app] | `CGEventSink` and `DisplayLayout` from CoreGraphics; wire into `AgentController`; surface `videoFailed` codes from `ScreenVideoSource`. Written by the architect, since it mirrors `InjectedEvent` one to one. | `Agent/CGEventSink.swift`, `DisplayLayoutProvider.swift`, `AgentController.swift`, `ScreenVideoSource.swift` |
| 12 | [mac-app] | Loopback checks §5.2 (recorded and real); first real run confirms the **[A]** items of §3.2. | `Agent/LoopbackViewer.swift`, `Agent/InputSelfTest.swift` |
| 13 | [ios-app] | `SessionModel`: `send`, `inputMode`, `inputStatus`, `viewport`, `videoFailed` handling with Retry, `releaseAll` on background. View-only banner. | `iOS/SessionModel.swift`, `SessionView.swift` |
| 14 | [ios-app] | `TouchSurfaceView`, `RemoteTrackpadView`, `DirectTouchView`. | `iOS/Input/TouchSurfaceView.swift`, `RemoteTrackpadView.swift`, `DirectTouchView.swift` |
| 15 | [ios-app] | `KeyCaptureView` (hardware keyboard), Shortcuts menu. | `iOS/Input/KeyCaptureView.swift`, `ShortcutsMenu.swift` |
| 16 | [ios-app] | `RemoteKeyboardView`, `KeyCapView`. | `iOS/Input/RemoteKeyboardView.swift`, `KeyCapView.swift` |
| 17 | [ios-app] | `RemoteScreenView`, `InputDeckView`, new `SessionView` layout and toolbar, stats line, debug tuning sheet. | `iOS/RemoteScreenView.swift`, `InputDeckView.swift`, `SessionView.swift`, `Input/TrackpadTuningView.swift` |
| 18 | [ios-app] [mac-app] | Simulator loopback, then device acceptance §5.3. Tune `TrackpadConfiguration` defaults. **M2 done when this passes.** | constants in `Kit/Sources/RDInput/TrackpadInterpreter.swift`, `PointerAcceleration.swift` |
| 19 | [mac-app] | Spike: lock screen and secure fields (§3.7). Record the result in §11 (implementation notes). | (notes only) |
| 20 | (docs) | README (Accessibility, `tccutil`, known limits), PLAN decisions log, §11 implementation notes here. | `README.md`, `docs/PLAN.md`, `docs/M2-DESIGN.md` |

## 9. What was verified, and how

Xcode 27.2 (27B52), `MacOSX27.2.sdk` and `iPhoneOS27.2.sdk`.

**Type-checked as Swift 6** (`swiftc -typecheck -swift-version 6`, throwaway files, nothing run or posted):

- macOS: `CGEventSource(stateID: .hidSystemState)`, `localEventsSuppressionInterval`, `userData`,
  `setLocalEventsFilterDuringSuppressionState`; the three `CGEvent` initializers of §3.2; `post(tap: .cghidEventTap)`;
  `setIntegerValueField` / `setDoubleValueField` with `.mouseEventClickState`, `.mouseEventDeltaX`,
  `.mouseEventButtonNumber`, `.keyboardEventAutorepeat`, `.scrollWheelEventScrollPhase`,
  `.scrollWheelEventMomentumPhase`, `.scrollWheelEventIsContinuous`, `.scrollWheelEventPointDeltaAxis1`;
  `CGScrollPhase`, `CGMomentumScrollPhase`; every `CGEventFlags` mask in §3.2; `keyboardSetUnicodeString`;
  `CGEvent(source: nil)?.location`; `CGEventSource.keyState` / `flagsState` / `buttonState`;
  `CGPreflightPostEventAccess`, `CGRequestPostEventAccess`; `IsSecureEventInputEnabled`; `CGDisplayBounds`;
  `NSEvent.doubleClickInterval`; `CGSessionCopyCurrentDictionary`; `kVK_*` from `Carbon.HIToolbox`.
- macOS, a compile **error** worth knowing: `kAXTrustedCheckOptionPrompt` is not concurrency-safe in Swift 6.
- iOS: `pressesBegan` with `UIPress.key.keyCode` / `modifierFlags` / `characters`; `event.coalescedTouches(for:)`,
  `preciseLocation(in:)`, `UITouch.TouchType.indirectPointer`; `UIPanGestureRecognizer.allowedScrollTypesMask`;
  `UITapGestureRecognizer.buttonMaskRequired`; `UIHoverGestureRecognizer`;
  `UIKeyCommand.wantsPriorityOverSystemBehavior`; `UIImpactFeedbackGenerator(style:view:)`;
  `AVMakeRect(aspectRatio:insideRect:)`; `UIUpdateLink(view:)`; `prefersPointerLocked`; `GCKeyboard`.

**Read in headers / swiftinterfaces:** the numeric values of `CGScrollPhase` and `CGMomentumScrollPhase`;
`UIKeyboardHIDUsage` values; `CGDisplayRegisterReconfigurationCallback`, `CGGetActiveDisplayList`;
`AXIsProcessTrustedWithOptions`; no `videoRect` on `AVSampleBufferDisplayLayer`; `NSCursor.currentSystem` deprecated;
SwiftUI `onGeometryChange`, `sensoryFeedback`, `ArrangementView`; the agent target's sandbox and hardened-runtime settings.

**Not verified (all [A] above):** everything about runtime behaviour. In particular: that the Accessibility
grant applies without a relaunch and that the prompt lists the agent; that a suppression interval of 0 stops the
local stutter; that modifier key codes produce `flagsChanged`; that apps honour synthetic scroll phases; that
posted key downs do not auto-repeat; the 20-unit Unicode limit; the Settings URL; the lock-screen dictionary key;
delivery to secure fields and the lock screen; which Cmd shortcuts iOS withholds; that modifier keys arrive as
their own `UIPress`. Steps 12, 15 and 19 settle them.

## 10. Open questions for the owner

1. **Direct-touch, one-finger pan:** scroll like iOS (recommended), or move the pointer without clicking?
2. **Scroll direction:** natural by default, with a setting (recommended), or follow the Mac's own setting?
3. **Drag in trackpad mode:** both tap-and-a-half and hold-to-drag on (recommended), or only one?
4. **Pointer confinement until M6:** keep the pointer on the streamed display (recommended), or let it cross to other displays?
5. **On-screen keyboard labels:** US ANSI only for M2 (recommended), or is another layout needed now?
6. **"Allow control" toggle in the agent menu** for video-only sessions: add it (recommended), or leave it out?

## Owner answers (2026-12-02)

1. Direct-touch one-finger pan **scrolls, like iOS**.
2. Scrolling is **natural by default**, with a setting to flip it.
3. Trackpad drag: **both** tap-and-a-half and hold-to-drag (default, not asked).
4. Until M6 the pointer **stays on the streamed display**.
5. On-screen keyboard labels: **US ANSI only** for M2 (default, not asked).
6. **Add an "Allow control" switch** to the agent menu for video-only sessions.

## 11. Implementation notes

Where the code differs from the sections above, the code is right and this list says how. Package API details as
built are in the doc comments; the notable differences:

- **Wire.** The `text` body is `u16 length + UTF-8` (not bare UTF-8), so a later field can still follow it.
  Carbon has 120 `kVK_` constants, not 121. `InputStatus` and `VideoFailed` live in `RDProtocol`.
- **Client.** `ClientSession.sendInput` **drops** events until the input stream is open (both `Hello`s must list
  `Capabilities.inputFeature`; the first cursor report means it is open). `inputSeq` is assigned when the sender
  drains the outbox, after coalescing, not at `sendInput`; "all applied" is `!hasPendingInput && ackSeq >= inputSeq`.
  Cursor reports arrive as `ClientSession.Event.cursor`.
- **Agent.** `AgentSession` polls `inputSink.status` every 250 ms and advertises `"input"` itself when it has a sink;
  `refreshInputStatus()` pushes at once. `CGEventSink` starts disabled; `AgentController` sets its status from the
  1 Hz poll of Accessibility, Allow Control, secure input, lock state and `NSEvent.doubleClickInterval`.
- **Clamping** keeps the left/top display edge exact and insets only right/bottom by 0.5 pt, so hot corners and a
  Dock at the edge still work.
- **Keyboard latching** sends the modifier down at the tap and up after the next key's release, so a latched ⌘ also
  applies to a trackpad click. `HIDKeyMap` maps PC-only keys (Print Screen → F13 and so on).
- **Direct touch** scrolls one view point per Mac point (`scrollPointsPerViewPoint = 1`), since the client does not
  know the display's size in points.
- **Natural scrolling** is in the toolbar's input-mode menu (release builds too), not only in the debug tuning sheet.

**[A] items settled** (step 12 `-rd.inputSelfTest real` on the MacBook Pro, then the device run):

| Item | Result |
|---|---|
| Accessibility grant applies without relaunch | Yes: the 1 Hz poll flipped to enabled and control worked mid-session. |
| HID-tap relative moves | Exact: a 100-pt square read back as 100.0 pt per side through `CGEvent(source: nil)?.location`. |
| Modifier keys | Posted as `flagsChanged`; `CGEventSource.flagsState(.hidSystemState)` showed Shift down, then up. |
| Synthetic phased scroll and momentum | Honoured in Safari and Finder. |
| Local-event suppression 0 | Not checked on its own; no stutter of the Mac's own trackpad was reported. |
| Loopback send → `ackSeq` round trip | Median ~3 ms (QUIC on 127.0.0.1). |
| iOS-reserved chords | Covered by the Shortcuts menu (⌘⇥ verified). |

Still open (not exercised): Caps Lock toggling, the 20-UTF-16-unit `text` chunk limit (no `text` events are sent by
the M2 UI), and typing into secure fields other than the login window.

## 12. M2 acceptance (2026-12-03): DONE

iPhone Duo → MacBook Pro over Tailscale, real hardware. The owner checked: pointer movement, click, double-click,
tap-and-a-half and hold-to-drag, drag-select, two-finger right-click, two-finger scroll with momentum, the on-screen
keyboard (latched and held ⌘ chords, Shift-arrows), the Shortcuts menu, direct touch (tap, scroll, long-press drag
and right-click), Allow Control switching to view-only, and stuck-key release when the app is killed. **All passed.**

**Lock screen (step 19 spike):** with the Mac locked from Shortcuts › Lock Screen, ScreenCaptureKit kept streaming
the lock screen and keys typed on the phone's on-screen keyboard reached the password field: the owner unlocked the
Mac from the phone. So HID-tap posts reach the login window, and `IsSecureEventInputEnabled` being on does not block
posted events. After a reboot there is still no user session and no agent (M11).

