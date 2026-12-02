# Remote Desktop — Project Plan

Control a MacBook Pro from an iPhone or iPad from anywhere, over Tailscale.

## 1. Goals

**v1 must:**
- Run on iPhone and iPad as one universal SwiftUI app.
- Show any of the Mac's displays (multi-monitor) with low latency over Tailscale, both on home Wi-Fi and on cellular.
- Provide full mouse and keyboard control: touch-as-trackpad mode, direct-touch mode, a hardware keyboard, and an iPad trackpad or mouse.
- Sync the clipboard in both directions.
- Stream the Mac's audio to the phone.
- Transfer files in both directions.
- Be secure: reachable only from my tailnet, and only from paired devices.

**Not in v1:** App Store distribution, Windows or Linux hosts, more than one viewer at a time, recording sessions.

**Target performance**

| Path | Glass-to-glass latency | Quality |
|---|---|---|
| Same LAN, direct Tailscale path | < 60 ms | 60 fps, near-lossless text |
| Cellular, direct path | < 120 ms | 30–60 fps, adaptive bitrate |
| Through a DERP relay (fallback) | Usable | Lower bitrate and resolution |

## 2. Architecture

```
┌──────────────── MacBook Pro ─────────────────┐            ┌──────────── iPhone / iPad ────────────┐
│ MacAgent (menu-bar app, LaunchAgent)         │            │ RemoteDesktop (SwiftUI)               │
│                                              │            │                                       │
│  ScreenCaptureKit ──► VideoToolbox encoder ──┼──┐      ┌──┼──► VTDecompression / AVSampleBuffer   │
│  (per display,        (HEVC/H.264,           │  │      │  │    DisplayLayer (Metal later)         │
│   + system audio)      low-latency RC)       │  │      │  │                                       │
│  Audio ──► Opus/AAC encoder ─────────────────┼──┤ QUIC ├──┼──► AVAudioEngine + jitter buffer      │
│  CGEvent injection ◄─────────────────────────┼──┤ over ├──┼─── Touch / keyboard / pointer input   │
│  NSPasteboard watcher ◄──────────────────────┼──┤ Tail-├──┼──► UIPasteboard                       │
│  File transfer service ◄─────────────────────┼──┤ scale├──┼──► Files / document picker            │
│                                              │  │      │  │                                       │
│  RemoteDesktopKit (shared Swift package) ────┼──┘      └──┼──── RemoteDesktopKit                  │
└──────────────────────────────────────────────┘            └───────────────────────────────────────┘
```

### 2.1 Shared package: `Packages/RemoteDesktopKit`

The package holds code both apps use, and it is testable with `swift test` (no simulator):

| Module | Responsibility |
|---|---|
| `RDProtocol` | Message types (control, input, clipboard, file, display list) and binary framing. Versioned (`protocolVersion`), with a handshake that negotiates capabilities. |
| `RDTransport` | The `Transport` protocol plus a `QUICTransport` implementation on Network.framework (`NWProtocolQUIC`). Hides how the connection reaches the peer (see §3). |
| `RDSecurity` | Pairing, key storage in the Keychain, and certificate pinning. |
| `RDMedia` | Shared codec helpers: NAL unit and parameter-set packing, frame headers, timestamps, and audio packet format. |

### 2.2 Transport: QUIC on Network.framework

QUIC gives several independent streams over one connection, has TLS 1.3 built in, and supports unreliable datagrams. That fits remote desktop better than TCP (where one lost packet stalls everything) or raw UDP (where we'd rebuild reliability and encryption ourselves).

| Channel | QUIC mechanism | Why |
|---|---|---|
| Control (handshake, display list, settings, stats) | Bidirectional stream | Reliable and ordered |
| Input (mouse, keys, scroll) | Bidirectional stream | Reliable and ordered, and the messages are tiny |
| Video | One unidirectional stream per frame, or datagrams | Losing an old frame never blocks a new one. Request a keyframe after a gap. |
| Audio | Datagrams | Late audio is useless, so drop it |
| Clipboard / files | Their own streams | Large transfers never delay input or video |

Fallback: if QUIC on iOS turns out to be a problem, use a TCP stream for control and input plus UDP for media. Because `Transport` is a protocol, only `RDTransport` would change.

### 2.3 Mac agent (`Apps/MacAgent`)

- **Form:** a menu-bar app (`LSUIElement`), launched at login with `SMAppService`. Shows status, a pairing QR code, connected clients, and settings.
- **Distribution:** Developer ID signed and notarized, **not sandboxed**. Posting CGEvents and some capture paths don't work in the App Sandbox. That's fine for a personal tool.
- **Permissions:** Screen Recording (ScreenCaptureKit) and Accessibility (posting CGEvents). The app shows a first-run checklist that links to the right System Settings panes.
- **Capture:** `SCStream` per display. Each frame arrives as an `IOSurface`-backed `CVPixelBuffer` with zero copy. Capture runs at the client's requested resolution and frame rate. Unchanged frames (`SCFrameStatus.idle`) are skipped to save bandwidth.
- **Encode:** a `VTCompressionSession` with low-latency rate control (`kVTVideoEncoderSpecification_EnableLowLatencyRateControl`), real time, no B-frames, and periodic or on-demand IDR frames. HEVC by default, H.264 as fallback. Bitrate is adjusted from client feedback (RTT, loss, decode-queue depth).
- **Cursor:** sent separately as shape plus position instead of baked into the video. The client draws it locally, so pointer movement feels instant even when video lags.
- **Audio:** ScreenCaptureKit `capturesAudio` (system audio, no virtual audio driver needed), encoded to Opus or AAC-LD in 10–20 ms packets.
- **Input injection:** `CGEvent` mouse (move, click, drag, scroll with pixel deltas) and keyboard (virtual key codes plus modifiers). Display coordinates are mapped with `CGDisplayBounds`.
- **Clipboard:** poll `NSPasteboard.changeCount` every 500 ms. Text, RTF, and images first. Size cap, plus echo suppression so the two sides don't bounce the same clipboard back and forth.
- **Files:** received files land in `~/Downloads/RemoteDesktop/`. Sending from the Mac uses a menu-bar "Send file to device…" item or drag and drop onto the menu-bar icon.
- **Keep-awake:** an optional "Prevent sleep while connected" setting plus a "Stay awake when on power" toggle, both through `IOPMAssertion`. A sleeping Mac is the #1 cause of "can't connect from anywhere" (see §6).

### 2.4 iOS / iPadOS client (`Apps/iOS`)

- **Hosts screen:** saved Macs (name, MagicDNS host, pairing status, last connected). You add one by scanning the agent's QR code.
- **Session screen:**
  - **Video:** `AVSampleBufferDisplayLayer` with the `DisplayImmediately` attachment. It's the simplest way to show low-latency HEVC and decodes in hardware. Move to `VTDecompressionSession` plus Metal later only if we need custom scaling or sharper text.
  - **Pinch-zoom and pan** of the remote screen, with the viewport following the cursor.
  - **Input modes:**
    - *Trackpad* (default on iPhone): relative pointer, tap to click, two-finger tap for right-click, two-finger scroll, tap-and-hold to drag.
    - *Direct touch*: tap where you want to click.
    - *iPad pointer:* `UIPointerInteraction` and indirect pointer events for a Magic Keyboard or trackpad or mouse, plus pointer lock (`prefersPointerLocked`) for true relative motion.
  - **Keyboard:** hardware keys through `pressesBegan` and `UIKey`. Cmd shortcuts are forwarded rather than handled by iOS where possible. The software keyboard gets an accessory bar with Esc, Tab, Ctrl, Opt, Cmd, the arrow keys, and Fn keys.
  - **Toolbar:** display picker (multi-monitor), quality preset, mute, clipboard actions, file send, disconnect, and a stats overlay (fps, bitrate, RTT, direct vs. relay path).
- **Audio:** `AVAudioEngine` playback with a small adaptive jitter buffer (around 40–80 ms). The audio session category is `.playback`, mixed with other apps.
- **Clipboard:** iOS shows a paste-permission prompt when an app reads `UIPasteboard`, so Mac → phone sync is automatic (we write to the phone's clipboard), and phone → Mac happens on demand (a "Send clipboard" button, or automatically when the app comes to the foreground, with a setting).
- **Files:** a document picker to send, a share-sheet extension ("Send to Mac") in v1.1, and received files saved to the app's Files-app folder.
- **Lifecycle:** iOS suspends the app in the background, so the session drops. Reconnect fast on return, using QUIC with a cached session plus a quick keyframe request.

## 3. Tailscale: which integration scales better?

You asked which option is more scalable. **Embedding Tailscale in the app (TailscaleKit / tsnet) is the more scalable option for *distribution***: anyone could install the app and join a tailnet without having the Tailscale app. **Using the existing Tailscale app is the more scalable option for *you* right now**: no extra code to maintain, nothing to keep in sync with Tailscale's releases, and no separate device slot in your tailnet.

**Decision:** v1 uses the existing Tailscale app on both devices. The client connects to the Mac's MagicDNS name (for example `macbook-pro.tailnet-name.ts.net`) or its `100.x.y.z` address. Everything network-related goes through `RDTransport`'s `Transport` protocol, so an embedded-Tailscale transport (`TailscaleKitTransport`) can be added later without touching the apps. That gives us both kinds of scalability.

**Tailscale-specific details:**
- **Bind only to the Tailscale interface:** the agent listens on the `100.x` address (or `utun` with the Tailscale IP), never on `0.0.0.0`. It's invisible on coffee-shop Wi-Fi even if the macOS firewall is off.
- **Tailscale ACLs:** restrict the agent's port (for example `tcp:7300` and `udp:7300`) to your own devices or a `tag:rd-client`.
- **Peer identity:** on each connection the agent calls Tailscale's LocalAPI `whois` (`tailscale whois <ip>`) to confirm the peer is your user and device. This is defense in depth on top of pairing.
- **Direct vs. relay:** show in the stats overlay whether the path is direct or through DERP. DERP relays are bandwidth-limited, so drop quality automatically when the path is relayed.
- **MTU:** Tailscale's MTU is 1280, so QUIC datagram and frame packing must stay under it.

## 4. Security

1. **Network layer:** WireGuard (Tailscale), plus ACLs, plus binding to the Tailscale interface only.
2. **Pairing:** the agent shows a QR code holding its host name, port, a one-time pairing token, and its certificate fingerprint. The client scans it, both sides exchange and pin certificates, and the client's key goes in the Keychain (Secure Enclave if possible). A device that isn't paired is rejected even if it's on the tailnet.
3. **Transport:** QUIC TLS 1.3 with mutual certificate pinning, not a public CA.
4. **On the Mac:** a visible "Connected: iPad" indicator in the menu bar, plus an optional notification on connect. A one-click "Disconnect all" and "Revoke device".
5. **Logging:** connection events only, never keystrokes or clipboard contents.

## 5. Milestones

Each milestone ends with something usable you can try on your own devices.

| # | Milestone | Done when |
|---|---|---|
| M0 | **Scaffolding** | Xcode workspace, both app targets, `RemoteDesktopKit` with `swift test` passing, CI building on macOS runners. |
| M1 | **Pixels on the phone** | The agent captures the main display, encodes H.264, and sends over QUIC. The iPhone shows it over Tailscale. Hardcoded host, no auth. |
| M2 | **Control** | Trackpad and direct-touch modes, clicks, drag, scroll, software and hardware keyboard. Accessibility permission flow. |
| M3 | **Secure pairing** | QR pairing, certificate pinning, Tailscale-only bind, `whois` check, revoke device. *From here on it's safe to leave running.* |
| M4 | **Feels native** | HEVC, adaptive bitrate, local cursor rendering, Retina-aware scaling, pinch-zoom, fast reconnect, stats overlay. |
| M5 | **Multi-monitor** | Display list in the handshake, a picker on the client, switching without reconnecting. |
| M6 | **Clipboard** | Text, RTF, and images in both directions, with echo suppression. |
| M7 | **Audio** | System audio streamed with low latency, plus a mute toggle. |
| M8 | **File transfer** | Both directions, with progress and resume, and a Files-app folder on the client. |
| M9 | **iPad polish** | Pointer lock with trackpad or mouse, keyboard shortcuts, Stage Manager and multiple windows, layouts for iPad sizes. |
| M10 | **Hardening** | Launch at login, keep-awake, crash-free reconnect testing on cellular, TestFlight build, a "Send to Mac" share extension. |

## 6. Risks and spikes (check before M1)

| Risk | Spike |
|---|---|
| **The Mac is asleep or behind the login screen.** After a reboot with FileVault, there is no user session, so there's no agent and Tailscale may not be up. | Test lid-closed and on-power behavior. Recommend "Prevent automatic sleeping on power adapter". Check whether ScreenCaptureKit and CGEvent work on the **lock screen** of a logged-in session, since typing the password remotely is required. |
| **Secure input fields** (password boxes) may block or alter injected keys. | Try CGEvent typing into a password field and into the lock screen. |
| **QUIC on iOS through the Tailscale VPN** (MTU 1280, datagram support). | A minimal echo app that measures RTT and throughput over the tailnet on cellular. |
| **DERP relay bandwidth** too low for video. | Force a relayed path (`tailscale ping` shows the path) and measure the bitrate you get. |
| **iOS clipboard paste prompts** are annoying. | Confirm whether the on-foreground sync triggers a prompt every time, and pick the UX. |
| **Apple developer account.** A free account's builds expire after 7 days on device. | Recommended: Apple Developer Program ($99/yr) for TestFlight and Developer ID notarization of the Mac agent. |

## 7. Tooling and testing

- **Xcode 26+**, Swift 6 with strict concurrency, and minimum OS of **iOS/iPadOS 26** and **macOS 26** (personal use, so target the latest and get the newest ScreenCaptureKit and Network.framework APIs).
- **Unit tests:** `RDProtocol` encode/decode round-trips, framing fuzz tests, and the bitrate controller (`swift test`).
- **Loopback test:** run the agent and a macOS test client on the same Mac to benchmark latency without the phone.
- **Network conditioning:** use Network Link Conditioner on the Mac and iPhone to simulate 4G/5G loss and latency.
- **Metrics:** each frame carries its capture timestamp and the client reports end-to-end latency, so every change has a measurable effect.

## 8. Decisions log

| Date | Decision | Why |
|---|---|---|
| 2026-12-02 | Custom Mac agent instead of built-in VNC | Latency, audio, multi-monitor, and file transfer all need control over capture and encoding |
| 2026-12-02 | Universal iPhone + iPad app | Same code; the iPad is the better remote-desktop screen |
| 2026-12-02 | Existing Tailscale app for v1, behind a `Transport` abstraction | Least work now; embedded TailscaleKit stays possible later |
| 2026-12-02 | QUIC (Network.framework) | Independent streams + datagrams + built-in TLS |
| 2026-12-02 | All v1 features: clipboard, audio, files, multi-monitor | User requirement; sequenced after core video and control (M5–M8) |
