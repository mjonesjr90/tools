# remote-desktop

Control a MacBook Pro from an iPhone, iPhone Duo or iPad from anywhere, over [Tailscale](https://tailscale.com).
On iPhone Duo, partially folding it like a laptop turns the bottom half into a keyboard and trackpad.

**Status:** M2 (control) done: the Mac's screen streams to the iPhone over Tailscale, and the phone controls the Mac as a trackpad, by direct touch, and with an on-screen or hardware keyboard. No authentication yet (M3). See [docs/PLAN.md](docs/PLAN.md) for the full plan, architecture, and milestones.

## Layout

```
remote-desktop/
├── Apps/
│   ├── iOS/                  ← universal iPhone, iPhone Duo + iPad SwiftUI client
│   └── MacAgent/             ← macOS menu-bar agent: capture, encode, input injection
├── Packages/
│   └── RemoteDesktopKit/     ← shared Swift package: protocol, QUIC transport, security, media helpers
├── docs/
│   └── PLAN.md
└── scripts/                  ← build, sign, and notarize helpers (Python)
```

## Requirements

- A Mac running macOS 26+ with the latest Xcode (iPhone Duo support needs a version newer than Xcode 26)
- An iPhone, iPhone Duo or iPad on the latest iOS/iPadOS
- Tailscale installed and signed in on both devices, with the same tailnet
- An Apple Developer Program membership (for TestFlight and for notarizing the Mac agent)

## Build and test

```bash
open RemoteDesktop.xcworkspace                      # schemes: RemoteDesktop (iOS), MacAgent (macOS)
swift test --package-path Packages/RemoteDesktopKit # shared logic, no simulator needed
```

Both apps sign automatically with team `DS9LN4472U`. Bundle IDs: `com.malcomjones.remotedesktop` (iOS) and
`com.malcomjones.remotedesktop.agent` (Mac agent, not sandboxed, hardened runtime).

## Running it

1. Build the **MacAgent** scheme and copy the app to `~/Applications/MacAgent.app` (a stable location so macOS
   keeps its permission).
2. System Settings › Privacy & Security › Screen & System Audio Recording: click **+**, add
   `~/Applications/MacAgent.app`, and switch it on. macOS may not list the agent by itself.
3. For control, System Settings › Privacy & Security › Accessibility: choose **Grant Accessibility…** in the agent's
   menu and switch the agent on. If it isn't listed, use **Show Agent in Finder** and drag it into the list (or
   click **+**). The grant applies without relaunching; until then sessions are view-only.
4. Open the agent and turn on **Listening** in its menu-bar menu. If the macOS firewall asks, allow incoming
   connections.
5. Run the **RemoteDesktop** scheme on the iPhone, enter the Mac's Tailscale address (the agent's menu lists it),
   and tap **Connect**.

> Until M3 (pairing) there is **no authentication**: while Listening is on, anyone who can reach the Mac on port
> 7300 can see the screen and, with **Allow Control** on, use the mouse and keyboard. Turn Listening off (or quit
> the agent) when you're done, and leave it off on untrusted networks.

### Input

- **Trackpad mode** (default): the whole picture is a trackpad. One finger moves the pointer; tap to click, double
  tap to double-click; tap-and-a-half or touch-and-hold then move to drag; two-finger tap to right-click; two
  fingers to scroll (natural direction by default, switchable in the tuning sheet).
- **Direct touch**: tap clicks where you touch, one finger scrolls, touch-and-hold then move drags, touch-and-hold
  and lift right-clicks.
- **Keyboard**: the toolbar's keyboard button shows a MacBook layout. Tap a modifier to latch it for the next key,
  double-tap to lock it, or hold it while pressing another key. A hardware keyboard works directly; chords iOS keeps
  for itself (⌘⇥, ⌘Space…) are in the toolbar's **Shortcuts** menu.
- **Allow Control** in the agent's menu switches the Mac to view-only without disconnecting.

Known limits: key labels are US ANSI (the Mac's active layout decides the characters typed), Caps Lock may not
toggle the Mac's state, and the pointer stays on the streamed display.

If Accessibility shows the agent as on but control stays view-only after a signing change, reset the grant and
add it again:

```bash
tccutil reset Accessibility com.malcomjones.remotedesktop.agent
```

Debug launch arguments for the agent: `-rd.listenAtLaunch YES` (start listening) and `-rd.selfTest YES` (stream to
itself for 5 s and write `~/Library/Application Support/RemoteDesktopAgent/selftest.log`), and
`-rd.inputSelfTest recorded|real` (drive an in-process session on loopback port 7301 with a scripted trackpad
timeline; `real` posts real events, moves the cursor round a 100-pt square and presses Shift, and needs
Accessibility). Event posting can be switched with `rd.eventSourceState` (`hid`, `combined`, `private`),
`rd.eventTap` (`hid`, `session`, `annotatedSession`) and `rd.scrollPhases` (`NO` for plain pixel deltas). The iOS app accepts
`-rd.host <address>` to prefill the host.
