# remote-desktop

Control a MacBook Pro from an iPhone or iPad from anywhere, over [Tailscale](https://tailscale.com).

**Status:** planning. See [docs/PLAN.md](docs/PLAN.md) for the full plan, architecture, and milestones.

## Layout

```
remote-desktop/
├── Apps/
│   ├── iOS/                  ← universal iPhone + iPad SwiftUI client
│   └── MacAgent/             ← macOS menu-bar agent: capture, encode, input injection
├── Packages/
│   └── RemoteDesktopKit/     ← shared Swift package: protocol, QUIC transport, security, media helpers
├── docs/
│   └── PLAN.md
└── scripts/                  ← build, sign, and notarize helpers (Python)
```

## Requirements

- A Mac running macOS 26+ with Xcode 26+
- An iPhone or iPad running iOS/iPadOS 26+
- Tailscale installed and signed in on both devices, with the same tailnet
- (Recommended) An Apple Developer Program membership for TestFlight and notarization
