# remote-desktop

Control a MacBook Pro from an iPhone, iPhone Duo or iPad from anywhere, over [Tailscale](https://tailscale.com).
On iPhone Duo, partially folding it like a laptop turns the bottom half into a keyboard and trackpad.

**Status:** M0 (scaffolding) done. See [docs/PLAN.md](docs/PLAN.md) for the full plan, architecture, and milestones.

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
