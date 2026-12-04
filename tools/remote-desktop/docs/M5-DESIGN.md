# M5 design: iPhone Duo laptop mode

Status: proposed. Scope: milestone M5 of [PLAN.md](PLAN.md) (§2.5 and the M5 row of §5). Builds on
[M2-DESIGN.md](M2-DESIGN.md) §4.4–4.5 (keyboard, trackpad, the overlay deck) and [M4-DESIGN.md](M4-DESIGN.md) §6–7
(the video box follows the view after 400 ms; `ViewportController`).

**Done when:** on the iPhone Duo, folded like a laptop, the Mac's screen is on the top half and a Mac keyboard with
a trackpad is on the bottom half; folded like a book, the screen is on the leading half and a trackpad with a key
row on the trailing half; flat (inner or outer display) it is the M4 full-screen view with the keyboard overlay.
Nothing is drawn in the fold or under a camera, the system toolbar is right on every display and orientation, and
the stream's resolution follows each pose with one restart.

**Shape of the milestone:** app layout only. **No wire change, no agent change, no Mac step.** Two small pure
types go into the package so the layout rules are tested with `swift test`.

**Not in M5:** three-finger swipes and tap-and-a-half drag (Q4), the iPad docked deck (M10), the display picker
(M6), any change to the trackpad or keyboard interpreters.

Markers: **[V]** = read in the Xcode 27.2 iOS SDK (`SwiftUICore` / `SwiftUI` `.swiftinterface`, their `.swiftdoc`
comments, UIKit headers). **[V, run]** = seen in a throwaway app on the **iPhone Duo simulator, iOS 27.2** (§6).
**[A]** = assumed; the step that first uses it confirms it. Nothing here was run on the real device.

## 1. Decisions at a glance

| Topic | Decision |
|---|---|
| Container | `ArrangementView { InputDeckView } secondary: { RemoteScreenView }` with `.arrangementViewStyle(.overlay)`, as PLAN §2.5. The system does the posing: layered when flat, screen on top / deck below when folded like a laptop, screen leading / deck trailing when folded like a book **[V, run]**. No posture code of our own. |
| Where it sits | **Inside** the session's `NavigationStack`, as its root content, inside the existing `fullScreenCover`. This differs from PLAN §2.5 ("outside any `NavigationStack`"): both were run, and only this one keeps the toolbar a vertical bar in the book pose (§2.3). |
| How the deck knows its pose | `@Environment(\.overlayArrangementZIndex)`: the primary view reads **1 when layered, 0 when side by side** **[V, run]**. Laptop vs. book is decided from the deck's own size, not from the hinge. |
| Deck contents | Layered: today's keyboard overlay, toggled from the toolbar. Laptop: keyboard above, trackpad below, both always shown. Book (or any deck too narrow for 34 pt keys): trackpad with the compact key row under it; the toolbar's keyboard button puts the full keyboard over the trackpad. Chosen by a pure `DeckLayout` (§3.1). |
| Picture placement | A pure `ScreenPlacement` picks the rectangle the picture is fitted into: the whole pane when the picture touches no toolbar band and no active camera region, otherwise the pane less those bands (§3.1). Replaces `.ignoresSafeArea()` on the screen view. |
| Fold | Nothing of ours spans it. The arrangement leaves the 40 pt division empty **[V, run]**; a black background shows there. Overlays (badge, banner, stats) move into the screen pane. |
| Cameras | Active `.occlusion` regions are passed to `ScreenPlacement`. On the simulator they always lie inside a toolbar band (§2.2), so this is a second line of defence. |
| Toolbar | System `toolbar` only. Every item is an image-labelled `Button` or `Menu`, which is what the vertical bar accepts **[V, doc]**. `visibilityPriority` keeps Disconnect and Keyboard longest. The keyboard button is hidden in the laptop pose. |
| Resolution | No new mechanism. The screen view reports the placement rectangle's size to `SessionModel.setViewSize`; M4's 400 ms debounce and "same picture, no restart" rule do the rest. One restart per pose change (§3.4). |
| Session across poses | Kept. Views keep their identity and the scene stays active through fold, unfold and the switch between displays **[V, run]**. |
| Deployment target | **27.0 → 27.1**: every API in this milestone is `anyAppleOS 27.1` **[V]** (Q2). The only project-file edit. |
| Wire, agent, package products | Unchanged. Two new files in `RDInput`. |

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
| Laptop screen pane 669 × 455.5 (82 / 0 / 0 / 0) | 669 × 373.5 | 575 × 373.5 | 1726 × 1122 |
| Book screen pane 455.5 × 669 (82 / 0 / 34 / 0) | whole pane | 455.5 × 296 | 1368 × 888 |

These rows are the unit tests. Zoom does not enter: a zoomed picture is clipped to the content rect.

```swift
/// What the input deck shows for a size (docs/M5-DESIGN.md §3.1). Rectangles are in the deck's points.
public enum DeckLayout: Sendable, Equatable {
    case hidden                                        // layered, keyboard off: draws nothing, takes no touches
    case overlay(keyboard: CGRect)                     // layered, keyboard on: the M2 overlay at the bottom edge
    case full(keyboard: CGRect, trackpad: CGRect)      // side by side with room for both
    case compact(trackpad: CGRect, keyRow: CGRect, keyboard: CGRect?)   // keyboard non-nil when toggled on: over the trackpad

    public struct Metrics: Sendable, Equatable {
        public var minKeyWidth: CGFloat = 34        // below this a full keyboard is not always shown
        public var rowHeightPerKeyWidth: CGFloat = 0.9
        public var minTrackpadHeight: CGFloat = 120
        public var keyRowHeight: CGFloat = 48
        public var spacing: CGFloat = 8
        public var overlayHeight: CGFloat = 260     // today's `idealHeight`
        public init()
    }

    /// - size: the deck's size inside its safe area.
    /// - isLayered: `overlayArrangementZIndex > 0`.
    public static func resolve(size: CGSize, isLayered: Bool, showsKeyboard: Bool,
                               layout: KeyboardLayout = .macANSI, metrics: Metrics = .init()) -> DeckLayout
}
```

- Layered: `.hidden` or `.overlay` (height `min(overlayHeight, 55 % of the deck)`, full width, bottom).
- Side by side: key unit = width ÷ `layout.width` (15 for `macANSI`). `.full` when the unit is at least
  `minKeyWidth` and the keyboard (unit × 0.9 × `layout.height()`) leaves `minTrackpadHeight` under it: keyboard at
  the top (next to the fold), trackpad below it across the full width. Otherwise `.compact`: key row at the
  bottom, trackpad above it, and with `showsKeyboard` the keyboard (function row dropped by its own rule) covers
  the trackpad.
- Expected: laptop deck 669 × 421.5 → `.full`, 44.6 pt keys, keyboard 229 tall, trackpad 184.5 tall. Book deck
  371.5 × 553 → `.compact` (24.8 pt keys), trackpad 497 tall.
- The trackpad spans the deck instead of being "sized like a MacBook trackpad" (PLAN §2.5): pointer travel is
  worth more than a palm rest that does nothing.

### 3.2 iOS views

```swift
// SessionView.streaming
NavigationStack {
    ArrangementView {
        InputDeckView(model: model, showsKeyboard: showsKeyboard, onLayout: { deckLayout = $0 })
    } secondary: {
        RemoteScreenView(model: model, capturesKeyboard: !showsTuning, showsStats: …)
    }
    .arrangementViewStyle(.overlay)
    .background(.black, ignoresSafeAreaEdges: .all)
    .navigationTitle(agentName) … .toolbar { sessionToolbar }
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

**`InputDeckView`** (moves to `Input/InputDeckView.swift`):
- Reads `overlayArrangementZIndex` and its size, resolves `DeckLayout`, reports it through `onLayout`, and
  respects its own safe area (the vertical bar in the book pose, the home indicator in the laptop pose).
- Draws `RemoteKeyboardView` (`.macANSI`, or `.compact` for the key row) and
  `RemoteTrackpadView(…).trackpadStyle(.surface)` in the resolved rectangles; `.hidden` is
  `Color.clear.allowsHitTesting(false)`. Material background only when layered; opaque when side by side.
- Both components stay standalone (`RDProtocol` + `RDInput` only); the deck is the one place that knows the model.
- A change of layout case sends `.releaseAll` (as hiding the keyboard does today), so no key stays down.

**`SessionModel`**, three small changes:
- `pinch(_:anchor:)` with `.pointer` or `.fingers`. The deck trackpad always pinches about the predicted pointer;
  its touch coordinates are not the screen pane's.
- Follow-the-pointer (M4 §7) also runs while the deck shows a trackpad, whatever the screen pane's input mode.
- `screenScale` comes from the view's `displayScale`. `UIScreen.main` describes the outer display even while the
  inner one is lit **[V, run]**; the scene's own `screen`, which `SessionModel` uses for the first request, was
  the lit one.

### 3.3 Toolbar

- One `toolbar`, unchanged items: Disconnect, Fit (while zoomed), Input Mode menu, Keyboard, Shortcuts, and
  Trackpad Tuning in DEBUG. All are `Button(_:systemImage:)` or `Menu(_:systemImage:)`, so the automatic
  `ToolbarItemAxisBehavior` puts them in either bar; text-only or custom-view items would be horizontal only
  **[V, doc]**. Nothing sets `axisBehavior` or `toolbarVerticalBehavior`.
- `visibilityPriority(.high)` on Disconnect and Keyboard, `.low` on Fit and Tuning (`ToolbarItemVisibilityPriority`,
  iOS 27.0 **[V]**). Five items fit the outer display's bar in both orientations **[V, run]**; a sixth is the
  first to overflow there.
- Keyboard is left out when `deckLayout` is `.full`. In `.compact` it toggles the keyboard over the trackpad.
- `.toolbarBackground(.hidden, for: .navigationBar)` stays. No custom bars.

### 3.4 Resolution follows the pose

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
34 pt boundary; a deck too short for both; rectangles never overlap or leave the deck), and `VideoSizePolicy.box`
for the six content sizes.

**Duo simulator** (Device Hub poses, or `simctl`-driven posture; iOS 27.2). The simulator needs a picture
without the Mac agent, so step 3 adds a DEBUG launch argument `-rd.demoSession YES`: a streaming `SessionModel`
with a still 3024 × 1964 test image in the display layer and input counted, not sent. Previews of `InputDeckView`
at 669 × 421.5, 371.5 × 553 and 466 × 678.

| Check | Poses |
|---|---|
| Screen and deck on the right sides; nothing but black in the fold | Laptop, book |
| Picture clear of the toolbar, the status cluster and the camera; sizes match §3.1 | All six |
| Toolbar axis and edge; all items reachable; Keyboard hidden in laptop | All six |
| Keyboard overlay toggles; taps beside it reach the screen | Four flat poses |
| Log shows one `video box` line per pose change, with the §3.1 numbers | Every transition, both directions |
| No key stuck after folding with a key held; latched modifiers released | Flat ↔ laptop ↔ book |

**iPhone Duo, TestFlight build** (`scripts/testflight.sh`): the same table with the real agent, plus what the
simulator cannot show: typing on 45 pt keys with the lower half flat on a table; trackpad reach and the home
indicator swipe at the deck's bottom edge; the fold angle at which the layout flips and whether it flaps;
restarts per fold in the stats overlay; outer-display readability at 382 × 248; the session surviving close and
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

**Assumed, with the step that settles it:** the device flips the layout once per fold and at similar angles (9);
the scene stays active on the real display switch (9); the inner camera's occlusion stays inactive while we do
not use the camera (9); `GeometryReader` re-evaluates when a region's `isActive` changes without a size change
(5; it did for the division); the home-indicator swipe does not fight a trackpad that stops at the bottom inset
(6, 9); `ArrangementView` behaves on iPad as a plain layered view (4, on an iPad simulator).

## 7. Risks

| # | Risk | Mitigation |
|---|---|---|
| **R1** | **The device is not the simulator**: the layout flaps near a threshold or passes through extra sizes, and every flip restarts the stream. | The 400 ms debounce already drops anything shorter. If restarts show on the device: larger box after 400 ms, smaller after 1.5 s (§3.4). The stats overlay's epoch and the `video box` log line make it visible. |
| R2 | `ArrangementView` inside the stack misbehaves on a later iOS, or Apple's "outside the stack" guidance turns out to matter. | Structure B is one move of the `NavigationStack` and was run. Last resort: our own two-pane layout from `onHingeChange` and the division region; both APIs are verified. |
| R3 | Keys or picture too small: 25 pt keys in the book pose's keyboard, a 382 pt picture on the outer display. | The thresholds are `DeckLayout.Metrics`; the book pose defaults to trackpad + key row; pinch-zoom and follow-the-pointer work in every pose. Q1 and Q5 are the levers. |
| R4 | A key or drag stays down across a fold. | Views are not rebuilt, so nothing is torn down by itself: the deck sends `.releaseAll` on every layout-case change; simulator check in §4. |
| R5 | The home-indicator swipe or the system's edge gestures fire while using the deck's trackpad. | The trackpad ends at the bottom safe-area inset; device check. `defersSystemGestures(on: .bottom)` is the next step if needed. |
| R6 | Raising the target drops a device still on iOS 27.0. | Q2; option (b) is a contained `#available` in `SessionView`. |
| R7 | Each pose change costs a keyframe (200+ KiB) on cellular. | Accepted: it is one per fold, and the M4 rate controller gives a keyframe 2 s of grace. |

## 8. Implementation steps

Paths are relative to `tools/remote-desktop/`. `Kit/` = `Packages/RemoteDesktopKit/`, `iOS/` =
`Apps/iOS/RemoteDesktop/`. Synchronized folders: new source files need no project edit. Each step leaves
`swift test` green and the iOS app building and usable on a non-Duo iPhone. There is **no [mac-app] step** and
the installed agent is not touched.

**Split:** [package] steps are the architect's; [ios-app] steps are the app engineer's. §3 is the contract; after
steps 1–2 the iOS work can go straight through.

| # | Tag | Step | Files |
|---|---|---|---|
| 1 | [package] | `ScreenPlacement` with the §3.1 table as tests. | `Kit/Sources/RDInput/ScreenPlacement.swift`; `Kit/Tests/RDInputTests/ScreenPlacementTests.swift` |
| 2 | [package] | `DeckLayout` and `Metrics` with tests; `VideoSizePolicy` tests for the six content sizes. | `Kit/Sources/RDInput/DeckLayout.swift`; `Kit/Tests/RDInputTests/DeckLayoutTests.swift`, `VideoSizePolicyTests.swift` |
| 3 | [ios-app] | Deployment target 27.1 (Q2). DEBUG `-rd.demoSession YES` (§4). | `Apps/iOS/RemoteDesktop.xcodeproj/project.pbxproj`; `iOS/SessionModel.swift`, `HostsView.swift` |
| 4 | [ios-app] | **Go/no-go.** `SessionView.streaming` becomes the §3.2 structure with today's deck and screen views unchanged inside it. Check in the simulator: six poses, panes on the right sides, toolbar as §2.1, keyboard overlay still works flat. Also an iPad simulator. | `iOS/SessionView.swift` |
| 5 | [ios-app] | `RemoteScreenView`: content rect from `ScreenPlacement`, occlusion regions, layers and direct touch framed to it, `setViewSize(contentRect.size)`, badge / banner / stats moved in. `displayScale` for the box. | `iOS/RemoteScreenView.swift`, `SessionView.swift`, `SessionModel.swift`, `StatsOverlay.swift` |
| 6 | [ios-app] | `InputDeckView` in its own file: z-index and size → `DeckLayout`, the three drawn cases, `releaseAll` on a case change, `onLayout`. `SessionModel.pinch(_:anchor:)` and following while the deck has a trackpad. Previews at the measured sizes. | `iOS/Input/InputDeckView.swift` (new), `RemoteScreenView.swift`, `SessionModel.swift`, `Input/RemoteTrackpadView.swift` |
| 7 | [ios-app] | Toolbar: priorities, Keyboard per `deckLayout`, check both bars on both displays. | `iOS/SessionView.swift`, `Input/ShortcutsMenu.swift` |
| 8 | [ios-app] | Resolution: walk every transition in the simulator and compare the `video box` log with §3.1; no code unless it differs. | `iOS/SessionModel.swift` |
| 9 | [ios-app] | **Device acceptance** (§4) from a TestFlight build; tune `Metrics`; R1's rule only if the device needs it; then docs: PLAN decisions log, README, §9 below. | `docs/PLAN.md`, `README.md`, `docs/M5-DESIGN.md` |

## 9. Implementation notes and deviations

*(Filled in as steps land, as in M4 §15.)*
