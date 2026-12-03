# remote-desktop

Control a MacBook Pro from an iPhone, iPhone Duo or iPad from anywhere, over [Tailscale](https://tailscale.com).
On iPhone Duo, partially folding it like a laptop turns the bottom half into a keyboard and trackpad.

**Status:** M3 (secure pairing) done: the Mac's screen streams to the iPhone over Tailscale, the phone controls the Mac as a trackpad, by direct touch, and with an on-screen or hardware keyboard, and only devices paired by QR code can connect, over Tailscale only. See [docs/PLAN.md](docs/PLAN.md) for the full plan, architecture, and milestones.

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
5. Run the **RemoteDesktop** scheme on the iPhone, tap **Add Mac**, and scan the code (or use **Copy Code** on the
   Mac and **Paste Code** on the phone). The Mac then appears in the phone's list; tap it to connect.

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
