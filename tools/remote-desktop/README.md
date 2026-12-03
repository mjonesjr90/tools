# remote-desktop

Control a MacBook Pro from an iPhone, iPhone Duo or iPad from anywhere, over [Tailscale](https://tailscale.com).
On iPhone Duo, partially folding it like a laptop turns the bottom half into a keyboard and trackpad.

**Status:** M1 (pixels on the phone) done: the Mac's screen streams to the iPhone over Tailscale. No input or authentication yet. See [docs/PLAN.md](docs/PLAN.md) for the full plan, architecture, and milestones.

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

## Running M1

1. Build the **MacAgent** scheme and copy the app to `~/Applications/MacAgent.app` (a stable location so macOS
   keeps its permission).
2. System Settings › Privacy & Security › Screen & System Audio Recording: click **+**, add
   `~/Applications/MacAgent.app`, and switch it on. macOS may not list the agent by itself.
3. Open the agent and turn on **Listening** in its menu-bar menu. If the macOS firewall asks, allow incoming
   connections.
4. Run the **RemoteDesktop** scheme on the iPhone, enter the Mac's Tailscale address (the agent's menu lists it),
   and tap **Connect**.

> M1 has **no authentication** and listens on every interface while Listening is on. Leave it off on untrusted
> networks until M3 (pairing).

Debug launch arguments for the agent: `-rd.listenAtLaunch YES` (start listening) and `-rd.selfTest YES` (stream to
itself for 5 s and write `~/Library/Application Support/RemoteDesktopAgent/selftest.log`). The iOS app accepts
`-rd.host <address>` to prefill the host.
