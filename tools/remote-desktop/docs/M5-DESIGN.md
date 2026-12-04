# M5 design: iPhone Duo laptop mode

Status: done (2026-12-04). Scope: milestone M5 of [PLAN.md](PLAN.md) (§2.5 and the M5 row of §5). Builds on
[M2-DESIGN.md](M2-DESIGN.md) §4.4–4.5 (keyboard, trackpad, the overlay deck) and [M4-DESIGN.md](M4-DESIGN.md) §6–7
(the video box follows the view after 400 ms; `ViewportController`).

**Done when:** on the iPhone Duo, folded like a laptop, the Mac's screen is on the top half and a Mac keyboard with
a trackpad is on the bottom half; folded like a book, the screen is on the leading half and a trackpad with a key
row on the trailing half; flat (inner or outer display) it is the M4 full-screen view with the keyboard overlay.
Nothing is drawn in the fold or under a camera, the system toolbar is right on every display and orientation, and
the stream's resolution follows each pose with one restart.

**Shape of the milestone:** app layout only. **No wire change, no agent change, no Mac step.** Two small pure
types go into the package so the layout rules are tested with `swift test`, and `TrackpadInterpreter` learns the
three-finger swipes.

**Not in M5:** the iPad docked deck (M10), the display picker (M6), three-finger *drag*, any change to the
keyboard interpreter. The owner's answers (§5) added the laptop pose's own control row and the three-finger
swipes; the text below is updated for them.

Markers: **[V]** = read in the Xcode 27.2 iOS SDK (`SwiftUICore` / `SwiftUI` `.swiftinterface`, their `.swiftdoc`
comments, UIKit headers). **[V, run]** = seen in a throwaway app on the **iPhone Duo simulator, iOS 27.2** (§6).
**[A]** = assumed; the step that first uses it confirms it. Nothing here was run on the real device.

## 1. Decisions at a glance

| Topic | Decision |
|---|---|
| Container | `ArrangementView { InputDeckView } secondary: { RemoteScreenView }` with `.arrangementViewStyle(.overlay)`, as PLAN §2.5. The system does the posing: layered when flat, screen on top / deck below when folded like a laptop, screen leading / deck trailing when folded like a book **[V, run]**. No posture code of our own. |
| Where it sits | **Inside** the session's `NavigationStack`, as its root content, inside the existing `fullScreenCover`. This differs from PLAN §2.5 ("outside any `NavigationStack`"): both were run, and only this one keeps the toolbar a vertical bar in the book pose (§2.3). |
| How the deck knows its pose | `@Environment(\.overlayArrangementZIndex)`: the primary view reads **1 when layered, 0 when side by side** **[V, run]**. Laptop vs. book is decided from the deck's own size, not from the hinge. |
| Deck contents | Layered: today's keyboard overlay, toggled from the toolbar. Laptop: keyboard above, trackpad below; the Keyboard button swaps that for a full-deck trackpad with the key row. Book (or any deck too narrow for 34 pt keys): trackpad with the compact key row under it; the toolbar's keyboard button puts the full keyboard over the trackpad. Chosen by a pure `DeckLayout` (§3.1). |
| Picture placement | A pure `ScreenPlacement` picks the rectangle the picture is fitted into: the whole pane when the picture touches no toolbar band and no active camera region, otherwise the pane less those bands (§3.1). Replaces `.ignoresSafeArea()` on the screen view. |
| Fold | Nothing of ours spans it. The arrangement leaves the 40 pt division empty **[V, run]**; a black background shows there. Overlays (badge, banner, stats) move into the screen pane. |
| Cameras | Active `.occlusion` regions are passed to `ScreenPlacement`. On the simulator they always lie inside a toolbar band (§2.2), so this is a second line of defence. |
| Toolbar | System `toolbar` in the flat, book and outer-display poses. Every item is an image-labelled `Button` or `Menu`, which is what the vertical bar accepts **[V, doc]**. `visibilityPriority` keeps Disconnect and Keyboard longest. |
| Laptop pose controls (Q1 = B) | The navigation bar and the status bar are hidden and the screen pane draws its own **36 pt control row** at its top: Disconnect, Fit (while zoomed), Input Mode, Keyboard, Shortcuts. The picture is fitted into the 669 × 419.5 pt under it (§3.1). The one custom bar in the app. |
| Deck trackpad (Q3) | Always a `TrackpadInterpreter` (relative pointer, taps, two-finger scroll, drags, swipes), whatever input mode the screen half is in. |
| Laptop gestures (Q5) | **Three-finger swipes are recognised in `TrackpadInterpreter` and leave it as ordinary key events on the existing input stream**: up ⌃↑ (Mission Control), down ⌃↓ (App Exposé), fingers left ⌃→ and right ⌃← (next / previous space). The same chords the Shortcuts menu has sent since M2, so **no agent change, no protocol change, no new Mac permission**. Because they are `.input` outputs, the deck trackpad and the flat overlay trackpad both get them with no view code. **Tap-and-a-half drag already exists** (M2 §4.2, on by default, with a lift grace); M5 only keeps it on in the deck. |
| Resolution | No new mechanism. The screen view reports the placement rectangle's size to `SessionModel.setViewSize`; M4's 400 ms debounce and "same picture, no restart" rule do the rest. One restart per pose change (§3.5). |
| Session across poses | Kept. Views keep their identity and the scene stays active through fold, unfold and the switch between displays **[V, run]**. |
| Deployment target | **27.0 → 27.1**: every API in this milestone is `anyAppleOS 27.1` **[V]** (Q2). The only project-file edit. |
| Wire, agent, package products | Unchanged. Two new files and one extended file in `RDInput`. |

## 2. What the system does (measured)

All **[V, run]** on the Duo simulator, safe area ignored unless said. Points; both displays are 3×.

### 2.1 Poses

| Pose | Lit screen | Hinge status | Deck z | Screen pane | Deck pane | Toolbar |
|---|---|---|---|---|---|---|
| Closed, portrait | outer 466 × 678 | `closed` | 1 | whole screen | whole screen (layered) | vertical, trailing, 84 wide |
| Closed, landscape | outer 678 × 466 | `closed` | 1 | whole screen | whole screen | vertical, on the camera's side (leading or trailing) |
| Open flat, landscape | inner 951 × 669 | `fullyOpen` | 1 | whole screen | whole screen | vertical, trailing |
| Open flat, portrait | inner 669 × 951 | `fullyOpen` | 1 | whole screen | whole screen | horizontal, top, 82 tall |
| **Laptop** (portrait, partly open) | inner 669 × 951 | `partiallyOpen` | 0 | (0, 0) 669 × 455.5 | (0, 495.5) 669 × 455.5 | horizontal, top of the screen pane |
| **Book** (landscape, partly open) | inner 951 × 669 | `partiallyOpen` | 0 | (0, 0) 455.5 × 669 | (495.5, 0) 455.5 × 669 | vertical, trailing: over the **deck** pane |

- Default edges are already the ones PLAN wants (secondary top / leading), so `overlayArrangementEdge` is not used.
- `splitArrangementAxis` stays `nil` under the overlay style, even side by side: it cannot tell laptop from book.
- The primary pane, layered, passes touches through wherever it draws nothing: a tap on an empty part of the
  deck reached the screen view underneath.
- A pose change, a rotation and the move between displays **do not rebuild the views**: no `onDisappear`, no
  new `UIViewRepresentable`, `@State` kept. `scenePhase` stays `active` from closed to open and back.
- The layout flips **once** per pose change, although `onHingeChange` reports the angle about 30 times a second
  on the way. Set to 172° the hinge still reads `fullyOpen` and the layout stays layered; at 20° it reads `closed`
  and the outer display is lit. The exact thresholds are the system's **[A]**.
- Closed → partly open goes through the full inner screen (669 × 951) for about 0.3 s before it splits.
- It works inside a `fullScreenCover`, which is where `SessionView` lives.

### 2.2 Reserved regions and safe areas

| Region (`GeometryProxy.reservedRegions(kind:options:)` **[V]**) | Measured |
|---|---|
| `.division` | 40 wide across the middle of the inner display, `margins` 20 on each side (the frame includes them). `isActive` only while partly open; flat it is returned only with `.includeInactive`. Inside a split pane it is not reported: the panes already end at it. |
| `.occlusion`, outer camera | 37 × 37, **active**, inside the vertical bar's band (portrait: x 400, y 29). |
| `.occlusion`, status cluster (time, battery) | Active. 84 wide and 82–174 tall at the top of the vertical bar, or 144 × 82 at the top trailing corner when the bar is horizontal. Gone with `.statusBarHidden()`. |
| `.occlusion`, inner camera | 58 × 37, **inactive** in every pose tried. |

Safe areas inside `NavigationStack`: top 82 (title, or the horizontal bar), bottom 34 (home indicator; 0 on the
screen pane in the laptop pose), and 84 on the vertical bar's side. In the book pose the 84 comes off the deck
pane, which leaves it 371.5 wide. `.toolbarVisibility(.hidden, for: .navigationBar)` removes the top 82 but the
vertical bar's 84 stays reserved.

### 2.3 Where the `NavigationStack` goes

| Structure | Laptop | Book |
|---|---|---|
| **A: stack around the arrangement (chosen)** | Bar across the top of the screen pane. | Vertical bar on the trailing edge with all items. |
| B: stack inside the secondary pane (PLAN's wording) | Same. | Horizontal bar over the 455 pt screen pane; the vertical bar's 84 pt is still reserved and holds only the clock. |

## 3. API contract

### 3.1 Package: `RDInput`, pure, no SwiftUI

```swift
/// Where the picture goes inside the screen pane (docs/M5-DESIGN.md §3.1).
public enum ScreenPlacement {
    public struct Insets: Sendable, Equatable { public var top, left, bottom, right: CGFloat }

    /// The rectangle the picture is aspect-fitted into, in the pane's points.
    /// - bounds: the pane's size with the safe area ignored.
    /// - insets: the pane's safe-area insets (left/right already resolved for layout direction).
    /// - occlusions: frames of the *active* occlusion regions, in the pane's coordinates.
    /// - aspect: picture width ÷ height; ≤ 0 or not finite returns the fully inset rectangle.
    public static func contentRect(bounds: CGSize, insets: Insets, occlusions: [CGRect], aspect: CGFloat) -> CGRect
}
```

Rule. Keep-outs are the top, left and right inset bands (each only if its inset is > 0) and the occlusions. The
bottom band is not one: it is the home indicator, and M4 already draws under it. Candidates, in this order: the
whole pane; the pane less left and right; less top; less top, left and right. The answer is the candidate whose
centred, fitted picture is **largest and touches no keep-out**; if none qualifies, the last candidate.

| Pane (insets top / left / bottom / right) | Content rect | Picture, Mac 3024 × 1964 | Video box, px |
|---|---|---|---|
| Outer portrait 466 × 678 (82 / 0 / 34 / 84) | 382 × 678 | 382 × 248 | 1146 × 746 |
| Outer landscape 678 × 466 (82 / 84 / 34 / 0) | 594 × 384 | 591 × 384 | 1774 × 1152 |
| Open landscape 951 × 669 (82 / 0 / 34 / 84) | 867 × 587 | 867 × 563 | 2602 × 1690 |
| Open portrait 669 × 951 (82 / 0 / 34 / 0) | whole pane | 669 × 434.5 | 2008 × 1304 |
| Laptop screen pane 669 × 455.5, bars hidden, control row passed as top inset (36 / 0 / 0 / 0) | 669 × 419.5 | 646 × 419.5 | 1938 × 1260 |
| The same for a 16 : 10 Mac (3456 × 2160) | 669 × 419.5 | 669 × 418 | 2008 × 1256 |
| Laptop screen pane with the system bar (82 / 0 / 0 / 0), kept as a test only | 669 × 373.5 | 575 × 373.5 | 1726 × 1122 |
| Book screen pane 455.5 × 669 (82 / 0 / 34 / 0) | whole pane | 455.5 × 296 | 1368 × 888 |

These rows are the unit tests. Zoom does not enter: a zoomed picture is clipped to the content rect.

**The 669 × 418 pt of the owner's answer holds for a 16 : 10 display.** The Mac streams 3024 × 1964 (1.54 : 1,
taller because of the menu-bar strip beside the notch), so at full width its picture is 434.5 pt tall and leaves
21 pt, too thin to touch. With a 36 pt row the picture is **646 × 419.5 pt, 97 % of the width**. The row's height
is `DeckLayout.Metrics.controlRowHeight`; the app passes it to `ScreenPlacement` as the top inset, so the
placement API does not change.

```swift
/// What the input deck shows for a size (docs/M5-DESIGN.md §3.1). Rectangles are in the deck's points.
public enum DeckLayout: Sendable, Equatable {
    case hidden                                        // layered, keyboard off: draws nothing, takes no touches
    case overlay(keyboard: CGRect)                     // layered, keyboard on: the M2 overlay at the bottom edge
    case full(keyboard: CGRect, trackpad: CGRect)      // side by side: the laptop deck
    case compact(trackpad: CGRect, keyRow: CGRect, keyboard: CGRect?)   // keyboard non-nil: it covers the trackpad

    /// The laptop pose (a deck beside the screen that fits keyboard and trackpad, toggled or not):
    /// the screen pane hides the system bars and draws the control row.
    public static func isLaptop(size: CGSize, isLayered: Bool, layout: KeyboardLayout = .macANSI,
                                metrics: Metrics = .init()) -> Bool

    public struct Metrics: Sendable, Equatable {
        public var minKeyWidth: CGFloat = 34        // below this a full keyboard is not always shown
        public var rowHeightPerKeyWidth: CGFloat = 0.9
        public var minTrackpadHeight: CGFloat = 120
        public var keyRowHeight: CGFloat = 48
        public var spacing: CGFloat = 8
        public var overlayHeight: CGFloat = 260     // today's `idealHeight`
        public var controlRowHeight: CGFloat = 36   // the laptop pose's control row, in the screen pane
        public init()
    }

    /// - size: the deck's size inside its safe area.
    /// - isLayered: `overlayArrangementZIndex > 0`.
    /// - keyboardToggled: the Keyboard button's state. Layered: show the overlay. Side by side: the
    ///   opposite of what the size gives by default.
    public static func resolve(size: CGSize, isLayered: Bool, keyboardToggled: Bool,
                               layout: KeyboardLayout = .macANSI, metrics: Metrics = .init()) -> DeckLayout
}
```

- Layered: `.hidden` or `.overlay` (height `min(overlayHeight, 55 % of the deck)`, full width, bottom).
- Side by side: key unit = width ÷ `layout.width` (15 for `macANSI`). `.full` when the unit is at least
  `minKeyWidth` and the keyboard (unit × 0.9 × `layout.height()`) leaves `minTrackpadHeight` under it: keyboard at
  the top (next to the fold), trackpad below it across the full width. Otherwise `.compact`: key row at the
  bottom, trackpad above it.
- `keyboardToggled`, side by side: a deck that fits both becomes `.compact` with no keyboard (a full-deck
  trackpad); a deck that does not gets the keyboard over its trackpad (function row dropped by the view's own
  rule). `isLaptop(size:isLayered:)` is true for a deck that fits both, toggled or not, so the control row does
  not come and go with the button. The app clears the toggle when `isLayered` changes.
- Expected: laptop deck 669 × 421.5 → `.full`, 44.6 pt keys, keyboard 229 tall, trackpad 184.5 tall. Book deck
  371.5 × 553 → `.compact` (24.8 pt keys), trackpad 497 tall.
- The trackpad spans the deck instead of being "sized like a MacBook trackpad" (PLAN §2.5): pointer travel is
  worth more than a palm rest that does nothing.

### 3.2 Laptop gestures: `TrackpadInterpreter`

```swift
/// What a three-finger swipe sends, by the direction the fingers move. `nil` sends nothing.
public struct ThreeFingerSwipes: Sendable, Equatable {
    public var up: KeyChord? = .missionControl      // ⌃↑
    public var down: KeyChord? = .appWindows        // ⌃↓, App Exposé
    public var left: KeyChord? = .spaceRight        // ⌃→: the desktop follows the fingers
    public var right: KeyChord? = .spaceLeft        // ⌃←
    public init()
    public static let off: ThreeFingerSwipes        // all nil: three fingers are ignored, as before M5
}

extension TrackpadConfiguration {
    public var threeFingerSwipes: ThreeFingerSwipes     // default: the four chords above
    public var swipeDistance: CGFloat                   // 40 pt of centroid travel
    public var swipeLandingWindow: TimeInterval         // 0.3 s from the first finger to the third
}
```

- **Recognition.** Three fingers down within `swipeLandingWindow` of the first, with no drag in progress, is a
  swipe candidate; whatever one or two of them had begun (a few points of pointer travel, a scroll, a pinch) is
  ended first, a scroll as `cancelled` with no momentum. When the three fingers' centroid has travelled
  `swipeDistance`, the larger axis decides the direction and the chord is sent **once**: modifiers down, key
  down, key up, modifiers up, as `TrackpadOutput.input`. Nothing more happens until every finger has lifted. A
  fourth finger, a late third finger, or a lift before the distance: nothing is sent and no click follows.
- **How it reaches the Mac.** As four `InputEvent.key` events on the input stream, injected by the agent like
  any key. macOS acts on ⌃↑, ⌃↓, ⌃← and ⌃→ when the Mission Control shortcuts are on in System Settings →
  Keyboard → Keyboard Shortcuts, which is the default; ⌃↑ from the Shortcuts menu passed M2's device test, the
  other three are **[A]** until step 10. A private gesture or Dock API was not considered: it would need the
  agent changed and is not supported.
- **No new `TrackpadOutput` case**, on purpose: both touch views switch over it exhaustively, so a new case
  would stop the iOS app compiling (as M4 step 13 did). No haptic either; a laptop trackpad gives none.
- **Tap-and-a-half** needs nothing new: `tapAndAHalfEnabled` (tap, touch again within 0.25 s, move or stay: the
  left button goes down; 0.3 s lift grace to reposition) is M2 code with tests. `DirectTouchInterpreter` is not
  changed: these are trackpad gestures.

### 3.3 iOS views

```swift
// SessionView.streaming
NavigationStack {
    ArrangementView {
        InputDeckView(model: model, keyboardToggled: keyboardToggled, onLayout: { deckLayout = $0; isLaptop = $1 })
    } secondary: {
        RemoteScreenView(model: model, capturesKeyboard: !showsTuning, showsStats: …)
    }
    .arrangementViewStyle(.overlay)
    .background(.black, ignoresSafeAreaEdges: .all)
    .navigationTitle(agentName) … .toolbar { sessionToolbar }
    .toolbarVisibility(isLaptop ? .hidden : .automatic, for: .navigationBar)
    .statusBarHidden(isLaptop)
}
```

**`RemoteScreenView`** (no `.ignoresSafeArea()` from outside any more; it ignores the safe area itself and reads it):
- A `GeometryReader` gives the pane size, `safeAreaInsets` and
  `reservedRegions(kind: .occlusion).filter(\.isActive)`; with the video aspect they go to
  `ScreenPlacement.contentRect`. `VideoDisplayView`, `CursorLayerView` and `DirectTouchView` are framed to that
  rectangle; the transparent trackpad surface and `KeyCaptureView` keep the whole pane.
- `model.setViewSize(contentRect.size)` replaces the `onGeometryChange` of the whole view.
- The badge, the input banner and the stats overlay move here from `SessionView`, laid out inside the content
  rect, so they stay with the picture, off the fold and clear of the bars. Stats hide under a keyboard only
  when the deck is layered.
- The chosen input mode still applies to the screen pane in the folded poses (Q3).
- With `isLaptop` it draws `SessionControlRow` across its top, `controlRowHeight` tall, and passes
  that height to `ScreenPlacement` as the top inset. The row holds the toolbar's items built from the same
  closures (one `SessionControls` value shared by the toolbar and the row, so the two cannot drift): Disconnect
  at the leading end, the rest trailing, each at least 44 pt wide, icons only with accessibility labels. Hiding
  both bars removed the top inset and the status occlusion in the book pose **[V, run]**; the laptop pose is
  **[A]** until step 5.

**`InputDeckView`** (moves to `Input/InputDeckView.swift`):
- Reads `overlayArrangementZIndex` and its size, resolves `DeckLayout`, reports it and `isLaptop` through `onLayout`, and
  respects its own safe area (the vertical bar in the book pose, the home indicator in the laptop pose).
- Draws `RemoteKeyboardView` (`.macANSI`, or `.compact` for the key row) and
  `RemoteTrackpadView(…).trackpadStyle(.surface)` in the resolved rectangles; `.hidden` is
  `Color.clear.allowsHitTesting(false)`. Material background only when layered; opaque when side by side.
- Both components stay standalone (`RDProtocol` + `RDInput` only); the deck is the one place that knows the model.
- The deck's trackpad uses `model.inputConfiguration` and is a trackpad in every input mode (Q3): the mode
  picker only changes the screen half.
- A change of layout case sends `.releaseAll` (as hiding the keyboard does today), so no key stays down.

**`SessionModel`**, three small changes:
- `pinch(_:anchor:)` with `.pointer` or `.fingers`. The deck trackpad always pinches about the predicted pointer;
  its touch coordinates are not the screen pane's.
- Follow-the-pointer (M4 §7) also runs while the deck shows a trackpad, whatever the screen pane's input mode.
- `screenScale` comes from the view's `displayScale`. `UIScreen.main` describes the outer display even while the
  inner one is lit **[V, run]**; the scene's own `screen`, which `SessionModel` uses for the first request, was
  the lit one.

### 3.4 Toolbar

- One `toolbar`, unchanged items: Disconnect, Fit (while zoomed), Input Mode menu, Keyboard, Shortcuts, and
  Trackpad Tuning in DEBUG. All are `Button(_:systemImage:)` or `Menu(_:systemImage:)`, so the automatic
  `ToolbarItemAxisBehavior` puts them in either bar; text-only or custom-view items would be horizontal only
  **[V, doc]**. Nothing sets `axisBehavior` or `toolbarVerticalBehavior`.
- `visibilityPriority(.high)` on Disconnect and Keyboard, `.low` on Fit and Tuning (`ToolbarItemVisibilityPriority`,
  iOS 27.0 **[V]**). Five items fit the outer display's bar in both orientations **[V, run]**; a sixth is the
  first to overflow there.
- Keyboard sets `keyboardToggled` (§3.1) in every pose.
- `.toolbarBackground(.hidden, for: .navigationBar)` stays. The laptop pose's control row (§3.3) is the only
  custom bar.

### 3.5 Resolution follows the pose

What M4 step 15 does today: `setViewSize` → 400 ms after the last change → build the box from the view size →
skip the request if the agent's fit gives the same picture → `requestVideo`. With M5:

| Fact | Consequence |
|---|---|
| The layout flips once per pose change (§2.1). | One `setViewSize`, one request 400 ms later. Until the new epoch arrives the old picture is scaled into the new rectangle, as on rotation. |
| Closed → folded passes through the full inner screen for about 0.3 s. | Under 400 ms, so the debounce drops the in-between size **[V, run]**. On the device the user's hand sets the pace **[A]**: a slow open costs one extra restart. |
| Every pose has its own picture size (§3.1 table). | The "same picture" rule never suppresses a pose change. Each is one restart with a keyframe; capture stays warm. |
| The size reported is now the content rect, not the pane. | On the outer display and in open landscape the box shrinks by the bar's band, and the picture is still 1 : 1. |
| Zoom and centre survive `setSizes` (M4 §7). | A zoomed view stays zoomed across a fold; **Fit** resets it. |
| The scene stays active across the display switch. | No `stopVideo` / background hold. If the device does report background **[A]**, M4 step 16 already resumes. |

Nothing in the debounce changes in M5. If the device shows restarts from a wobbling hinge (R1), the fix is one
rule in `scheduleVideoUpdate`: a larger box after 400 ms, a smaller one after 1.5 s.

## 4. Testing

**`swift test`:** the §3.1 table for `ScreenPlacement` (plus: an active occlusion outside every band forces the
inset; no insets returns the pane; a zero aspect), `DeckLayout` (layered on / off; the two measured decks; the
34 pt boundary; a deck too short for both; the toggle in each pose; rectangles never overlap or leave the deck),
`VideoSizePolicy.box` for the content sizes, and scripted touches for the swipes: each direction sends its chord
once; fingers landing one by one; a swipe that began as a scroll cancels the scroll; too short, too late, a
fourth finger, or `.off` send nothing; no click or drag follows; a cancel mid-swipe.

**Duo simulator** (Device Hub poses, or `simctl`-driven posture; iOS 27.2). The simulator needs a picture
without the Mac agent, so step 4 adds a DEBUG launch argument `-rd.demoSession YES`: a streaming `SessionModel`
with a still 3024 × 1964 test image in the display layer and input counted, not sent. Previews of `InputDeckView`
at 669 × 421.5, 371.5 × 553 and 466 × 678.

| Check | Poses |
|---|---|
| Screen and deck on the right sides; nothing but black in the fold | Laptop, book |
| Picture clear of the toolbar, the status cluster and the camera; sizes match §3.1 | All six |
| Toolbar axis and edge; all items reachable | Five poses |
| No system bar; control row above the picture, every control works; Keyboard swaps the deck to a full trackpad | Laptop |
| Three-finger swipe in the deck trackpad and over the flat picture shows the chord in the demo session's input count | Laptop, flat |
| Keyboard overlay toggles; taps beside it reach the screen | Four flat poses |
| Log shows one `video box` line per pose change, with the §3.1 numbers | Every transition, both directions |
| No key stuck after folding with a key held; latched modifiers released | Flat ↔ laptop ↔ book |

**iPhone Duo, TestFlight build** (`scripts/testflight.sh`): the same table with the real agent, plus what the
simulator cannot show: typing on 45 pt keys with the lower half flat on a table; trackpad reach and the home
indicator swipe at the deck's bottom edge; the fold angle at which the layout flips and whether it flaps;
restarts per fold in the stats overlay; the four swipes against the real Mac (Mission Control, App Exposé, both
space directions) and that a three-finger landing never clicks or scrolls; the control row's 36 pt targets; outer-display readability at 382 × 248; the session surviving close and
reopen; heat and battery over a ten-minute laptop session.

## 5. Open questions for the owner

Recommendation first in each.

1. **Laptop pose: the toolbar or a bigger picture?** (a) **Keep the system bar above the picture: 575 × 373 pt
   (1726 × 1122 px), Mac menu bar fully visible** — recommended for M5, it is PLAN's "no custom bars" and costs
   nothing; (b) hide the navigation and status bars in this pose and put the controls in a 44 pt row of the deck:
   the picture becomes 669 × 434 pt (16 % wider), the deck loses a row, and it is a custom bar; (c) let the
   picture run under the bar as the flat view does today: full width, but the buttons cover the Mac's menu bar.
2. **Deployment target.** (a) **Raise iOS 27.0 → 27.1** — recommended: every Duo API is 27.1, the Duo cannot run
   less, and it avoids a second layout path; any iPad or iPhone still on 27.0 must update; (b) stay on 27.0 with
   `if #available(iOS 27.1, *)` and the M4 layout as the fallback.
3. **Touching the screen half while folded.** (a) **It keeps the chosen input mode (trackpad or direct touch)**
   — recommended: no hidden mode switch, and Direct Touch is one menu away; (b) force direct touch on the screen
   whenever the deck shows a trackpad, like a touch-screen laptop.
4. **Three-finger swipes (Mission Control, Spaces) and tap-and-a-half drag** from PLAN §2.5's trackpad list.
   (a) **After M5, once the deck has been used** — recommended: the Shortcuts menu already sends Mission Control,
   and touch-and-hold already drags; (b) add them to `TrackpadInterpreter` now as one more [package] step.
5. **Outer display.** (a) **Picture beside the vertical bar: 382 × 248 pt in portrait, 591 × 384 in landscape** —
   recommended, nothing is covered; (b) under the bar as M4 does today: 466 × 303 and 678 × 440, with the buttons
   and the camera over the picture's edge.

### Owner answers (2026-12-04)

| # | Answer |
|---|---|
| 1 | **Laptop pose: hide the bars and add our own control row** (option B, chosen from to-scale mockups of all three). The picture is 669×418 pt, and a thin custom row of Disconnect, keyboard, shortcuts and input mode sits in the leftover strip of the top half. This differs from the recommendation; the flat, book and outer-display poses keep the system toolbar. |
| 2 | Raise the deployment target to **iOS 27.1**. |
| 3 | The screen half keeps the chosen input mode when folded. The owner's condition: **the deck's trackpad acts as a true laptop trackpad**, moving the pointer as a laptop's would, whatever mode the screen half is in. |
| 4 | **Outer display: picture beside the vertical bar** (382×248 pt in portrait). |
| 5 | **Add three-finger swipes** (Mission Control, switching spaces) **and tap-and-a-half drag in M5**, in the deck trackpad and the flat overlay trackpad alike. |

**What the answers changed** (the numbering above is the coordinator's: its 4 is Q5 here, its 5 is Q4):

- Q1 = B: §1, §3.1 (the laptop rows and the aspect note: 646 × 419.5 pt for this Mac, 669 × 418 only at 16 : 10),
  §3.3 (control row), §3.4, steps 6 and 8.
- Q3: the deck trackpad is always a `TrackpadInterpreter` (§3.3).
- Q4 here (gestures): §3.2 and step 3. Tap-and-a-half drag was already there; the question was wrong to list it
  as missing.

## 6. What was verified, and how

**Read in the Xcode 27.2 iOS SDK** (all `anyAppleOS 27.1` / `ios(27.1)` unless noted): `ArrangementView(primary:secondary:)`,
`arrangementViewStyle(_:)`, `ArrangementViewStyle` with `.automatic` (resolves to split), `.split`, `.overlay`
("layers the primary view over the secondary view in z-order") and `.axes(_:)` on both;
`overlayArrangementEdge(_:)` for `VerticalEdge?` and `HorizontalEdge?`; `EnvironmentValues.overlayArrangementZIndex`,
`splitArrangementAxis`, `toolbarVerticalEdge`; `ReservedRegion` (`id`, `kind`, `frame` "including the margins",
`margins`, `isActive`), `Kind.occlusion` / `.division`, `QueryOptions.includeInactive`,
`GeometryProxy.reservedRegions(kind:options:layoutDirectionBehavior:)`; `DeviceHinge` (`status`: `closed`,
`partiallyOpen`, `fullyOpen`; `angle`), `DeviceHingeContext`, `onHingeChange(isEnabled:_:)`;
`ToolbarItemAxisBehavior` (`automatic`, `horizontalOnly`, `verticalPreferred`) and its doc comment;
`toolbarVerticalBehavior(_:)` (`automatic`, `disabled`), `toolbarVerticalCompressionBehavior(_:)`;
`ToolbarItemVisibilityPriority` (iOS 27.0). UIKit: `UIArrangementViewController`, `UIOverlayArrangement`,
`UIViewReservedRegion`, `UIView.reservedRegions(ofKind:options:)`, `UIHinge`, `UIHingeInteraction`. There is no
"posture" type: laptop and book are the same hinge status in two orientations.

**Run on the iPhone Duo simulator (iOS 27.2):** one throwaway SwiftUI app, built with `swiftc` against the
simulator SDK, logging geometry to a file; poses set through the simulator's hinge and rotation controls. It was
removed afterwards and the simulator left open and flat.

| Spike | Result |
|---|---|
| Overlay arrangement in six poses, safe area ignored and respected | §2.1 and §2.2, every number. |
| Environment values in both panes | z-index 1 / 0 layered, 0 / 0 side by side; split axis always `nil`; `toolbarVerticalEdge` trailing, leading or `nil`. |
| Tap on a clear part of the layered primary | Reaches the secondary. |
| `onAppear` / `onDisappear`, a `UIViewRepresentable`, `@State`, `scenePhase` across closed → laptop → flat → laptop and closed → open | Nothing rebuilt, state kept, phase stays `active`. |
| Hinge at 172° and 20°; timing of closed → partly open | `fullyOpen` and layered; `closed` on the outer display; full inner size for 0.27–0.34 s before the split. |
| The arrangement inside `NavigationStack`, around it, and inside a `fullScreenCover`; toolbar with five image items | §2.3; five items fit every bar. |
| `.toolbarVisibility(.hidden)` and `.statusBarHidden()` in a folded pose | Top inset and status occlusion go; the vertical bar's inset stays. |
| `UIScreen.main` vs. the scene's `screen` with the inner display lit | 466 × 678 vs. 951 × 669; scale 3 on both. |

**Assumed, with the step that settles it:** the device flips the layout once per fold and at similar angles (10);
the scene stays active on the real display switch (10); the inner camera's occlusion stays inactive while we do
not use the camera (10); `GeometryReader` re-evaluates when a region's `isActive` changes without a size change
(6; it did for the division); the home-indicator swipe does not fight a trackpad that stops at the bottom inset
(7, 10); `ArrangementView` behaves on iPad as a plain layered view (5, on an iPad simulator); hiding the bars
in the laptop pose frees the top of the screen pane as it did in the book pose (5); macOS acts on injected ⌃↓,
⌃← and ⌃→ as it does on ⌃↑ (10).

## 7. Risks

| # | Risk | Mitigation |
|---|---|---|
| **R1** | **The device is not the simulator**: the layout flaps near a threshold or passes through extra sizes, and every flip restarts the stream. | The 400 ms debounce already drops anything shorter. If restarts show on the device: larger box after 400 ms, smaller after 1.5 s (§3.5). The stats overlay's epoch and the `video box` log line make it visible. |
| R2 | `ArrangementView` inside the stack misbehaves on a later iOS, or Apple's "outside the stack" guidance turns out to matter. | Structure B is one move of the `NavigationStack` and was run. Last resort: our own two-pane layout from `onHingeChange` and the division region; both APIs are verified. |
| R3 | Keys or picture too small: 25 pt keys in the book pose's keyboard, a 382 pt picture on the outer display. | The thresholds are `DeckLayout.Metrics`; the book pose defaults to trackpad + key row; pinch-zoom and follow-the-pointer work in every pose. Q1 and Q5 are the levers. |
| R4 | A key or drag stays down across a fold. | Views are not rebuilt, so nothing is torn down by itself: the deck sends `.releaseAll` on every layout-case change; simulator check in §4. |
| R5 | The home-indicator swipe or the system's edge gestures fire while using the deck's trackpad. | The trackpad ends at the bottom safe-area inset; device check. `defersSystemGestures(on: .bottom)` is the next step if needed. |
| R6 | Raising the target drops a device still on iOS 27.0. | Q2; option (b) is a contained `#available` in `SessionView`. |
| R7 | Each pose change costs a keyframe (200+ KiB) on cellular. | Accepted: it is one per fold, and the M4 rate controller gives a keyframe 2 s of grace. |
| R8 | A swipe does nothing because the Mac's Mission Control shortcuts are off or remapped, or three fingers landing unevenly move the pointer or scroll first. | The chords are `ThreeFingerSwipes` values, so a remap is data; the README says which shortcuts must be on. The landing window ends what the first fingers began; its length and the 40 pt distance are configuration, tuned on the device. |
| R9 | The custom control row drifts from the system toolbar, or its 36 pt targets are too small. | One `SessionControls` value feeds both; the height is a `Metrics` value and the picture gives up 1.5 pt of width per point of row. |

## 8. Implementation steps

Paths are relative to `tools/remote-desktop/`. `Kit/` = `Packages/RemoteDesktopKit/`, `iOS/` =
`Apps/iOS/RemoteDesktop/`. Synchronized folders: new source files need no project edit. Each step leaves
`swift test` green and the iOS app building and usable on a non-Duo iPhone. There is **no [mac-app] step** and
the installed agent is not touched.

**Split:** [package] steps are the architect's; [ios-app] steps are the app engineer's. §3 is the contract; after
steps 1–3 the iOS work can go straight through.

| # | Tag | Step | Files |
|---|---|---|---|
| 1 | [package] | `ScreenPlacement` with the §3.1 table as tests. | `Kit/Sources/RDInput/ScreenPlacement.swift`; `Kit/Tests/RDInputTests/ScreenPlacementTests.swift` |
| 2 | [package] | `DeckLayout` and `Metrics` with tests; `VideoSizePolicy` tests for the six content sizes. | `Kit/Sources/RDInput/DeckLayout.swift`; `Kit/Tests/RDInputTests/DeckLayoutTests.swift`, `VideoSizePolicyTests.swift` |
| 3 | [package] | Three-finger swipes: `ThreeFingerSwipes`, the three configuration values, the `threeFingers` mode in `TrackpadInterpreter`; scripted touch tests. On by default, so the M4 views already send them. | `Kit/Sources/RDInput/TrackpadInterpreter.swift`; `Kit/Tests/RDInputTests/ThreeFingerSwipeTests.swift` |
| 4 | [ios-app] | Deployment target 27.1 (Q2). DEBUG `-rd.demoSession YES` (§4). | `Apps/iOS/RemoteDesktop.xcodeproj/project.pbxproj`; `iOS/SessionModel.swift`, `HostsView.swift` |
| 5 | [ios-app] | **Go/no-go.** `SessionView.streaming` becomes the §3.3 structure with today's deck and screen views unchanged inside it. Check in the simulator: six poses, panes on the right sides, toolbar as §2.1, keyboard overlay still works flat; hiding both bars in the laptop pose frees the top of the screen pane. Also an iPad simulator. | `iOS/SessionView.swift` |
| 6 | [ios-app] | `RemoteScreenView`: content rect from `ScreenPlacement`, occlusion regions, layers and direct touch framed to it, `setViewSize(contentRect.size)`, badge / banner / stats moved in. `displayScale` for the box. | `iOS/RemoteScreenView.swift`, `SessionView.swift`, `SessionModel.swift`, `StatsOverlay.swift` |
| 7 | [ios-app] | `InputDeckView` in its own file: z-index and size → `DeckLayout`, the drawn cases, `releaseAll` on a case change, `onLayout`, the toggle cleared on a pose change. `SessionModel.pinch(_:anchor:)` and following while the deck has a trackpad. Previews at the measured sizes. | `iOS/Input/InputDeckView.swift` (new), `RemoteScreenView.swift`, `SessionModel.swift`, `Input/RemoteTrackpadView.swift` |
| 8 | [ios-app] | Controls: `SessionControls` shared by the toolbar and the new `SessionControlRow`; bars hidden and the row shown when `DeckLayout.isLaptop`; toolbar priorities; check both bars on both displays. A "Three-Finger Swipes" toggle in the tuning sheet. | `iOS/SessionView.swift`, `SessionControlRow.swift` (new), `Input/ShortcutsMenu.swift`, `Input/TrackpadTuningView.swift` |
| 9 | [ios-app] | Resolution: walk every transition in the simulator and compare the `video box` log with §3.1; no code unless it differs. | `iOS/SessionModel.swift` |
| 10 | [ios-app] | **Device acceptance** (§4) from a TestFlight build; tune `Metrics` and the swipe values; R1's rule only if the device needs it; then docs: PLAN decisions log, README (the Mac shortcuts the swipes need), §9 below. | `docs/PLAN.md`, `README.md`, `docs/M5-DESIGN.md` |

## 9. Implementation notes and deviations

*(Filled in as steps land, as in M4 §15.)*

**Steps 1–3 (package).**

- `ScreenPlacement.pictureRect(in:aspect:)` is public too: the picture, fitted and centred in a rectangle. Sharing
  an edge with a band is not touching it. Without a usable aspect the answer is the pane less its top and side
  bands.
- `DeckLayout.isLaptop(size:isLayered:layout:metrics:)` is a static function, not a property of the value: a
  laptop deck toggled to a bare trackpad is `.compact`, like the book deck, and only the size tells them apart.
  `Metrics.overlayMaxShare` (0.55) is the layered keyboard's limit.
- Swipes: the third finger must land within 0.3 s of the **first**; a drag in progress is never turned into a
  swipe (two more fingers end it, as before). Diagonals go to the larger axis, a tie to the vertical one. With
  `ThreeFingerSwipes.off` the interpreter behaves exactly as before M5.
- **The swipes are on by default and need no app code**: the M4 touch views pass `.input` outputs straight
  through, so a rebuilt app sends them from the transparent trackpad surface already. `DirectTouchInterpreter`
  is unchanged.
- Tap-and-a-half needed no code; its M2 tests stand.
- Checked: `swift test` and `CI=true swift test` (153 tests in `RDInput`), no warnings; the Mac agent and the
  iOS app build unchanged (the iOS build's only warnings are the known iOS 27 deprecations in
  `RDMedia/VideoDisplaySink.swift`, M4 §15).

**Steps 4–8 (iOS app).** Built for the iOS Simulator with no new warnings; `swift test` unchanged and green. Not yet
run in a simulator by the app engineer: every layout check of §4 is open.

- **Demo session** (`-rd.demoSession YES`, DEBUG): `SessionModel.startDemo()` from `HostsView` once per launch. The
  still picture is set as the display layer's `contents` (no encoder, and no call to the deprecated enqueue API
  outside `RDMedia`); that it shows under `AVSampleBufferDisplayLayer` is **[A]** until the first simulator run.
  The demo also draws a pointer moved by the relative and absolute moves it is sent (so the deck trackpad and
  follow-the-pointer can be seen), logs keys and buttons as `demo input …` (the swipe chords show there), logs
  `video box` without requesting anything, and refreshes the statistics' input count once a second.
- **Overlays** sit in the **unzoomed picture rectangle** less the home-indicator band, not the content rectangle:
  in open portrait the content rectangle is the whole pane, whose top is under the bar; the picture never is.
- **Scale**: the view's `displayScale` is passed with the size (`setViewSize(_:scale:)`). While it equals the scene
  screen's `scale`, that screen's `nativeScale` is still used, so non-Duo devices keep M4's box exactly.
- **Pinch** `.pointer` before the pointer is known zooms about the picture's centre (the screen's trackpad surface
  now covers the pane, so its finger points are no longer picture points); `.fingers` is direct touch's.
- **RTL**: the pane's layers are laid out left-to-right (the Mac's screen is never mirrored) and occlusions are
  read with `layoutDirectionBehavior: .fixed`; the control row keeps the user's direction.
- **Toolbar**: the primary group became one `ToolbarItem` per control so each can carry a `visibilityPriority`
  (Disconnect and Keyboard `.high`, Fit and Tuning `.low`). The control row also has Trackpad Tuning in DEBUG, so the
  sheet stays reachable with the bars hidden. The tuning sheet got a Swipe Distance slider beside the toggle.
- **Deck**: opaque `systemGray6` beside the screen; the layered keyboard's material is drawn down into the home
  indicator band explicitly. `DeckLayout.kind` / `hasTrackpad` / `showsKeyboard` are app-side extensions.
  `RemoteTrackpadView` and `ShortcutsMenu` needed no change.

**Simulator walk (iPhone Duo, iOS 27.2), after steps 4–8.**

- Fixed: the screen pane's `GeometryReader` ignored the safe area and so read zero insets; the picture ran under
  the vertical bar. An outer reader that respects the safe area now supplies the insets.
- Fixed: after a fold the Keyboard icon could show the state from before the fold, because the toggle was cleared
  in a second layout pass. The toggle now records the pose it was pressed in (`keyboardToggle: Bool?`, the deck's
  `isLayered`), and a toggle from the other pose counts as off.
- Seen in all six poses: panes on the right sides, black fold, toolbar on the right axis, picture clear of the bars,
  laptop control row with the Keyboard button swapping the deck to a full trackpad, the deck trackpad moving the
  pointer. One `video box` line per pose change, all equal to the §3.1 table. Three-finger swipes are not
  testable in the simulator (two touches at most); they wait for the device.

**Step 10.** The owner tested TestFlight build 202612040248 on the iPhone Duo and reported it working. No
`Metrics` or swipe values were changed, and R1's hysteresis rule was not needed.
