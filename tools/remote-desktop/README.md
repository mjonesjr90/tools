# remote-desktop

Control a MacBook Pro from an iPhone, iPhone Duo or iPad from anywhere, over [Tailscale](https://tailscale.com).
On iPhone Duo, partially folding it like a laptop turns the bottom half into a keyboard and trackpad.

**Status:** M5 (iPhone Duo laptop mode) done: the Mac's screen streams to the iPhone over Tailscale in HEVC at a bitrate that adapts to the link, and the phone draws the Mac's pointer locally, zooms with a pinch, and reconnects by itself. The phone controls the Mac as a trackpad, by direct touch, and with an on-screen or hardware keyboard. On the iPhone Duo, folded like a laptop, the Mac is on the top half and a keyboard and trackpad are on the bottom half. Only devices paired by QR code can connect, and only over Tailscale. See [docs/PLAN.md](docs/PLAN.md) for the full plan, architecture, and milestones.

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
4. In the agent's menu choose **Pair New Device…**. This turns on **Listening** (on the Mac's Tailscale address
   only) and shows a QR code that is good for one device and 2 minutes. If the macOS firewall asks, allow
   incoming connections.
5. Install the iOS app from TestFlight (*Tandem Remote Desktop*; see [docs/TESTFLIGHT.md](docs/TESTFLIGHT.md)) or run the **RemoteDesktop** scheme on the iPhone. Tap **Add Mac**, and scan the code (or use **Copy Code** on the
   Mac and **Paste Code** on the phone). The Mac then appears in the phone's list; tap it to connect.

### Updating the agent

`scripts/deploy-agent.sh` builds the agent, swaps it into `~/Applications`, and checks it within 30 s: it's running, it's listening on Tailscale, and a loopback self-test gets screen frames. If any check fails, it puts the previous build back. It won't deploy while a viewer is connected, or deploy a build signed differently, since that would lose Screen Recording and Keychain access. `scripts/deploy-agent.sh --rollback` restores the previous build by hand.

### Video and network (M4)

- **Codec:** HEVC when both sides can, otherwise H.264. The phone has an **H.264 Only** switch, and after three HEVC decode errors in 5 s it falls back by itself.
- **Bitrate:** the Mac adapts bitrate, frame rate and, as a last resort, resolution to the link, from how fast frames actually leave. Ceilings:
  - 3 Mbit/s and 30 fps through a Tailscale relay (DERP)
  - **Cellular Limit** on the phone: 8 Mbit/s by default
  - 1.5 Mbit/s in Low Data Mode

  A dropped link doesn't lower the resolution, and quality returns within seconds of the link coming back.
- **Picture size:** the stream matches the phone's pixels, and grows when you zoom in (on cellular, up to the 1.5× step).
- **Pointer:** drawn on the phone at its predicted position, using the Mac's own cursor shapes.
- **Reconnect:** in the background the connection is kept for 20 s with video stopped. After a drop, the phone reconnects by itself, showing the last picture under "Reconnecting…". The same phone reconnecting replaces its own stale session, instead of getting "busy". The Mac keeps capture warm for 20 s after a viewer leaves, so the Screen Recording indicator stays on that long.
- **Stats overlay:** the input mode menu → **Statistics** → Compact or Detailed.
- **Rate log:** for tuning, `defaults write com.malcomjones.remotedesktop.agent rd.rateLog -bool YES` makes the agent write `~/Library/Application Support/RemoteDesktopAgent/rate.csv`. `-rd.rateControl fixed` turns adaptation off.

### Security

- **Pairing:** each device has its own P-256 key in the Secure Enclave and a self-signed certificate made in the
  app. Pairing swaps fingerprints through the QR code (which also carries a one-time token), and from then on
  both sides pin each other's certificate over mutual TLS 1.3. Unpaired devices are refused at the handshake.
- **Tailscale only:** the agent binds only its Tailscale addresses (100.64.0.0/10, fd7a:115c:a1e0::/48), waits if
  Tailscale is off, and asks `tailscale whois` that each peer belongs to the same Tailscale user. If `whois`
  can't run the agent admits the paired device and shows a warning, unless **Require Tailscale Identity Check**
  is on.
- **Revoke:** **Paired Devices › *device* › Revoke…** disconnects that device at once and refuses it from then on.
  **Disconnect All** ends every session, closes pairing and turns Listening off. On the phone, swipe a Mac to
  **Forget** it.
- **Log:** **Show Connection Log** reveals `~/Library/Application Support/RemoteDesktopAgent/connections.log`
  (connection events only: listening, pairings, sessions, refusals, revokes; never screen, input or codes).
- Listening is remembered across launches, and is on by default once a device is paired.
- Tailscale ACLs are a second fence: limiting port 7300 on the Mac to your own devices keeps strangers on a
  shared tailnet from even reaching the handshake.
- The phone shows as "iPhone" on the Mac: iOS gives apps only the generic device name.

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

- **Three-finger swipes** on any trackpad: up for Mission Control, down for App Exposé, left and right to switch
  spaces. They are sent as ⌃↑, ⌃↓, ⌃→ and ⌃←, so the Mac's Mission Control shortcuts must be on (System
  Settings › Keyboard › Keyboard Shortcuts › Mission Control; on by default).

### Clipboard (M7)

- **Mac → phone:** what you copy on the Mac during a session is on the phone's clipboard within a second, with
  nothing to tap. Nothing is sent at connect; **Get Mac Clipboard** in the session's clipboard panel fetches what is
  there now.
- **Phone → Mac:** the clipboard button (filled when the phone has a new copy) opens a panel. Its **Paste** button
  sends the phone's clipboard to the Mac and presses ⌘V there, so it lands at the Mac's cursor. Turn off **Also
  Press ⌘V on the Mac** to only put it on the Mac's clipboard. No ⌘V while the Mac is view-only.
- **Send Automatically on Return** (Settings on the Macs screen, off by default) sends a new copy when you come back
  to the app. iOS asks *Allow Paste?* each time unless you set *Settings › Remote Desktop › Paste from Other Apps*
  to **Allow**.
- Text, rich text and images. Images up to 8 MB on Wi-Fi and 1 MB on cellular (*Images on Cellular*); text only
  in Low Data Mode. **Receive Mac Copies** turns off the automatic Mac → phone direction.
- **Not sent:** items password managers mark as concealed, transient or auto-generated (the agent menu's **Include
  Private Items** sends them), Finder file copies, and Universal Clipboard items from other devices. What the app
  writes stays on that device: it is not passed on to your other devices through Universal Clipboard.
- **Share Clipboard** in the agent's menu turns sharing off on the Mac. Neither side logs clipboard contents.

### iPhone Duo (M5)

- **Folded like a laptop** (portrait, partly open): the Mac on the top half under a row of controls (Disconnect,
  Fit, input mode, Keyboard, Shortcuts); a keyboard above a trackpad on the bottom half. The bottom trackpad is
  always a trackpad, whatever input mode the top half is in. **Keyboard** swaps the bottom half for a full-size
  trackpad with a row of keys.
- **Folded like a book** (landscape, partly open): the Mac on the left, a trackpad and a row of keys on the right;
  **Keyboard** puts the full keyboard over the trackpad.
- **Flat, open or closed:** the M4 view, with the picture beside the toolbar instead of under it.
- Each pose change asks the Mac for a picture of the new size once; the session stays connected across folds.
- For working on the layout without a Mac, a Debug build launched with `-rd.demoSession YES` opens a demo
  session with a still test picture; input is logged, not sent.

Known limits: key labels are US ANSI (the Mac's active layout decides the characters typed), Caps Lock may not
toggle the Mac's state, and the pointer stays on the streamed display.

If Accessibility shows the agent as on but control stays view-only after a signing change, reset the grant and
add it again:

```bash
tccutil reset Accessibility com.malcomjones.remotedesktop.agent
```

Debug launch arguments for the agent: `-rd.listenAtLaunch YES` (start listening), `-rd.allowLocalPeers YES` (admit
connections from this Mac's own addresses, so the Simulator can pair), `-rd.identitySelfTest YES` (load the agent's
identity and run a mutual-TLS handshake with it), `-rd.selfTest YES` (stream to a loopback agent of its own for 5 s;
results in `~/Library/Application Support/RemoteDesktopAgent/selftest.log`), and
`-rd.inputSelfTest recorded|real` (drive an in-process session on loopback port 7301 with a scripted trackpad
timeline; `real` posts real events, moves the cursor round a 100-pt square and presses Shift, and needs
Accessibility). Event posting can be switched with `rd.eventSourceState` (`hid`, `combined`, `private`),
`rd.eventTap` (`hid`, `session`, `annotatedSession`) and `rd.scrollPhases` (`NO` for plain pixel deltas). The debug
self-tests and the loopback viewer use throwaway identities that pin each other, so they never touch the paired list.
The iOS app accepts `-rd.pair <code>` (pair without the camera, when Add Mac opens) and `-rd.identitySelfTest YES`.
