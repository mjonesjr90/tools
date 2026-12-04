# Remote Desktop — Project Plan

Control a MacBook Pro from an iPhone or iPad from anywhere, over Tailscale.

## 1. Goals

**v1 must:**
- Run on iPhone (including **iPhone Duo**) and iPad as one universal SwiftUI app.
- On iPhone Duo, turn into a **mini laptop when partially folded**: the Mac's screen on the top half and a full keyboard plus trackpad on the bottom half (§2.5).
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
- **Reusable input components:** the keyboard and trackpad are standalone SwiftUI views (`RemoteKeyboardView`, `RemoteTrackpadView`) that produce `RDProtocol` input events. The same components are used in the overlay on a flat screen, in the Duo's folded laptop mode (§2.5), and in an optional docked mode on iPad.

### 2.5 iPhone Duo: folded "laptop mode"

Sources: [Designing for iPhone Duo (HIG)](https://developer.apple.com/design/human-interface-guidelines/designing-for-iphone-duo), [Preparing your app for iPhone Duo](https://developer.apple.com/documentation/technologyoverviews/preparing-your-app-for-iphone-duo), [`ArrangementView`](https://developer.apple.com/documentation/swiftui/arrangementview), [`ReservedRegion`](https://developer.apple.com/documentation/swiftui/reservedregion).

**What the device does.** iPhone Duo has a compact, wide outer display and a large inner display, plus a center hinge. It can be closed, fully open, or partially folded like a book (fold runs vertically) or like a laptop (fold runs horizontally). When it's partially open, the system reports the fold as an active **division** reserved region. When it's fully open, the division is inactive.

**How the app behaves in each pose:**

| Pose | Layout |
|---|---|
| **Closed** (outer display) | Full-screen Mac view, trackpad-style touch, controls in the system's vertical side bar. Same as a regular iPhone. |
| **Fully open** (inner display, flat) | Full-screen Mac view. The keyboard and trackpad are an optional floating overlay you can toggle. |
| **Partially folded like a laptop** (horizontal fold) | ⭐ **Laptop mode:** the Mac's screen fills the top half, and the bottom half becomes an input deck with a Mac-layout keyboard and a trackpad below it. Nothing is drawn in the fold. |
| **Partially folded like a book** (vertical fold) | The Mac's screen on the leading half; a trackpad plus a compact key row (Esc, Tab, modifiers, arrows, a button that brings up the keyboard) on the trailing half. |

**How it's built: `ArrangementView` with the overlay style.** This is exactly the case the overlay style is designed for: layered views when the screen is flat, and separate sides of the fold when it's partially open.

```swift
ArrangementView {
    InputDeckView(session: session)      // primary: keyboard + trackpad
} secondary: {
    RemoteScreenView(session: session)   // secondary: the Mac's screen
}
.arrangementViewStyle(.overlay)
```

- **Flat** (closed or fully open): the primary view (the input deck) layers over the secondary (the Mac's screen). The deck is hidden by default and shown as a translucent overlay on demand.
- **Folded like a laptop:** the system puts the secondary view on **top** and the primary view on the **bottom**. That gives the screen-above, keyboard-below laptop layout with no posture-detection code of our own.
- **Folded like a book:** secondary leading, primary trailing. That gives the screen beside the trackpad.
- `InputDeckView` reads its own size and the active pose to choose between the full deck (keyboard + trackpad) and the compact deck (trackpad + key row).
- Following Apple's guidance, the arrangement view sits **outside** any `NavigationStack` or `NavigationSplitView` content containers, and the toolbar is attached around it.

**Input deck design (bottom half in laptop mode):**
- **Keyboard:** a custom Mac-layout keyboard view, *not* the iOS system keyboard. It sends raw macOS virtual key codes, so Cmd, Option, Ctrl and Fn work and shortcuts like Cmd-Tab and Cmd-Space reach the Mac. Modifiers can be latched (tap) or held (hold plus a second finger), and multi-touch allows chords. Keys give haptic feedback via `.sensoryFeedback` and key-repeat on hold. The layout scales to the half-screen size, with a Fn row that can collapse.
- **Trackpad:** a strip below the keyboard, sized like a MacBook trackpad relative to the keyboard.
  - One finger moves the pointer. It uses acceleration curves that feel like macOS.
  - Tap to click; two-finger tap or click to right-click.
  - Two-finger scroll, with momentum.
  - Tap-and-a-half or three-finger drag to drag.
  - Pinch to zoom the *local* view of the Mac screen.
  - Three-finger swipes for Mission Control and switching Spaces, which the agent sends as Ctrl-arrow key shortcuts.
- **Layout:** if the deck is too short for both keyboard and trackpad (small half, landscape), the trackpad takes the full deck and a key-row button opens the keyboard over it.
- **Pose changes:** keep the session and the video stream running when the pose changes, and only resize the layout. Ask the agent to change its encode resolution to match the new size of the screen view, after a short debounce.

**Other Duo requirements:**
- **Vertical toolbars:** on the outer display, and in landscape on the inner display, the system places toolbars on the side. The session toolbar uses system `toolbar` items with both a title and an SF Symbol (`Label`), grouped with `ToolbarItemGroup`, and with `visibilityPriority` so that Disconnect, Keyboard toggle and Display picker overflow last. No custom bars.
- **Cameras:** the screen view stays clear of the always-active outer camera by reading `reservedRegions(kind: .occlusion)` from `GeometryProxy`. The stats overlay and floating controls do the same.
- **Fold in custom layouts:** any custom layout that doesn't use the arrangement view checks `reservedRegions(kind: .division)` and keeps content off the fold. Use `.includeInactive` to reserve space ahead of time and avoid jumps when the device folds.
- **Aspect ratio:** the Mac's display is 16:10, and each half of the inner display has a different shape, so the screen view aspect-fits into its half and can be pinch-zoomed.
- **Testing:** preview each pose with Xcode's **Device Hub** and the iPhone Duo simulator, then test on the real device.
- **SDK:** build with the latest Xcode. Apple notes that apps built with Xcode 26 and earlier don't extend under the status bar and camera on iPhone Duo.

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
| M2 | **Control** | Trackpad and direct-touch modes, clicks, drag, scroll, hardware keyboard. The custom `RemoteKeyboardView` and `RemoteTrackpadView` components are built here and used as an overlay. Accessibility permission flow. |
| M3 | **Secure pairing** | QR pairing, certificate pinning, Tailscale-only bind, `whois` check, revoke device. *From here on it's safe to leave running.* |
| M4 | **Feels native** | HEVC, adaptive bitrate, local cursor rendering, Retina-aware scaling, pinch-zoom, fast reconnect, stats overlay. |
| M5 | **iPhone Duo laptop mode** | `ArrangementView` overlay layout. Fold it like a laptop and you get the screen on top and keyboard plus trackpad below; fold it like a book and you get the screen beside the trackpad. Vertical toolbars correct, camera regions avoided, resolution follows pose changes, tested in Device Hub and on device. |
| M6 | **Multi-monitor** | Display list in the handshake, a picker on the client, switching without reconnecting. |
| M7 | **Clipboard** | Text, RTF, and images in both directions, with echo suppression. |
| M8 | **Audio** | System audio streamed with low latency, plus a mute toggle. |
| M9 | **File transfer** | Both directions, with progress and resume, and a Files-app folder on the client. |
| M10 | **iPad polish** | Pointer lock with trackpad or mouse, keyboard shortcuts, Stage Manager and multiple windows, layouts for iPad sizes, an optional docked input deck. |
| M11 | **Hardening** | Launch at login, keep-awake, crash-free reconnect testing on cellular, TestFlight build, a "Send to Mac" share extension. |

## 6. Risks and spikes (check before M1)

| Risk | Spike |
|---|---|
| **The Mac is asleep or behind the login screen.** After a reboot with FileVault, there is no user session, so there's no agent and Tailscale may not be up. | Test lid-closed and on-power behavior. Recommend "Prevent automatic sleeping on power adapter". Check whether ScreenCaptureKit and CGEvent work on the **lock screen** of a logged-in session, since typing the password remotely is required. |
| **Secure input fields** (password boxes) may block or alter injected keys. | Try CGEvent typing into a password field and into the lock screen. |
| **QUIC on iOS through the Tailscale VPN** (MTU 1280, datagram support). | A minimal echo app that measures RTT and throughput over the tailnet on cellular. |
| **DERP relay bandwidth** too low for video. | Force a relayed path (`tailscale ping` shows the path) and measure the bitrate you get. |
| **iOS clipboard paste prompts** are annoying. | Done in M7: the panel's system Paste button sends without a prompt; the automatic send prompts unless *Paste from Other Apps* is *Allow* (M7-DESIGN §2.1). |

## 7. Tooling and testing

- **The latest Xcode** (newer than Xcode 26, which iPhone Duo's full-screen layout requires) and Swift 6 with strict concurrency. Target the **latest iOS/iPadOS SDK** (needed for `ArrangementView` and `ReservedRegion`) and **macOS 26+** for the agent. This is for personal use, so we target the newest APIs.
- **Device Hub** in Xcode, to preview the iPhone Duo's poses.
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
| 2026-12-02 | All v1 features: clipboard, audio, files, multi-monitor | User requirement; sequenced after core video, control and Duo laptop mode (M6–M9) |
| 2026-12-02 | iPhone Duo laptop mode built with `ArrangementView` `.overlay` | The system already puts secondary on top and primary below when folded like a laptop, so we don't need our own posture detection |
| 2026-12-02 | Apple Developer Program (have it) | iOS builds go through TestFlight (no 7-day expiry); the Mac agent is signed with Developer ID and notarized; one Team ID used for both apps' signing and Keychain sharing |
| 2026-12-02 | Custom keyboard instead of the iOS system keyboard | Needs raw Mac key codes, Cmd/Option/Fn, chords, and a layout that fits half the screen |
| 2026-12-02 | Async `NetworkConnection<QUIC>` API; one uni stream per video frame; JSON control messages; new `RDSession` module | See [M1-DESIGN.md](M1-DESIGN.md). Verified on device: QUIC over Tailscale works and survives Wi-Fi → cellular |
| 2026-12-02 | M1 done | iPhone Duo over Tailscale: 2034×1326 at 60 fps H.264, 20–60 ms capture-to-display, 15–40 ms RTT |
| 2026-12-02 | Binary input events on one reliable bidi stream; client-side acceleration, click counts, momentum and key repeat; raw touches into pure interpreters; new `RDInput` module | See [M2-DESIGN.md](M2-DESIGN.md). Keeps the agent a thin injector and the gesture logic testable with `swift test` |
| 2026-12-03 | M2 done | iPhone Duo over Tailscale: trackpad and direct touch, clicks, drag, scroll, on-screen and hardware keyboards, Shortcuts menu all pass; the Mac's lock screen streams and can be unlocked from the phone |
| 2026-12-03 | M3: `swift-certificates` in-process certificates, Secure Enclave keys, mutual pinning, QR pairing with a one-time token, Tailscale-only bind, `whois` (allow and warn), Mac Keychain entitlement | See [M3-DESIGN.md](M3-DESIGN.md) §10 for the owner's answers. The Mac is registered to the team for its development profile |
| 2026-12-03 | M3 done | iPhone Duo: pairs by QR and streams over Tailscale; an unpaired client is refused at the handshake; a revoked device is dropped mid-session and refused afterwards; nothing answers on the LAN address or loopback |
| 2026-12-04 | M4: HEVC by default with an H.264 switch; agent-side adaptive bitrate from send delay, gate refusals and client latency; local cursor from `+[NSCursor currentSystemCursor]`; warm capture 20 s; same-device takeover; remote agent updates with automatic rollback; TestFlight brought forward from M11 | See [M4-DESIGN.md](M4-DESIGN.md) §11 for the owner's answers. Protocol version stays 1 (additive). The App Store Connect record is *Tandem Remote Desktop*; the bundle ID is unchanged |
| 2026-12-04 | M4 done | iPhone Duo over Tailscale (TestFlight build): HEVC, stats overlay, pixel-matched picture, background resume, automatic reconnect after airplane mode, pinch-zoom with sharp zoomed text, local pointer with the Mac's shapes, cellular ceiling. The first device test exposed an outage walking the resolution down; fixed in the rate controller |
| 2026-12-04 | M5: laptop pose hides the system bars and draws its own control row; iOS 27.1 minimum; the deck trackpad is always a trackpad; outer display keeps the picture beside the toolbar; three-finger swipes sent as Mission Control key chords | See [M5-DESIGN.md](M5-DESIGN.md) §5 for the owner's answers. No wire or agent change. The laptop picture is 646 × 419.5 pt for a 3024 × 1964 Mac (669 × 418 only at 16 : 10) |
| 2026-12-04 | M5 done | iPhone Duo simulator in all six poses (layout, video box per pose, keyboard toggle across folds), then the owner's iPhone Duo from TestFlight build 202612040248 |
| 2026-12-04 | M7 (clipboard) is done before M6 (multi-monitor) | The owner's decision. The milestone numbers keep their meaning; only the order changes. Clipboard does not need the display list. See [M7-DESIGN.md](M7-DESIGN.md) |
| 2026-12-04 | M7: the system Paste button sends on demand, automatic send on return is opt-in; nothing sent at connect, plus Get Mac Clipboard; concealed items stay on the Mac (agent switch); images 8 MiB on Wi-Fi, 1 MiB on cellular, text only in Low Data Mode; our writes stay local | See [M7-DESIGN.md](M7-DESIGN.md) §7 for the owner's answers. Additive feature `"clipboard"`; protocol version stays 1 |
| 2026-12-04 | M7: Paste also presses ⌘V on the Mac (a panel switch turns it off) | The owner's device test: a copy that only reached the Mac's clipboard looked like nothing happened |
| 2026-12-04 | M7 done | Simulator, agent self-test (`CLIPBOARD RESULT pass checks=11/11`), then the owner's iPhone Duo both ways from TestFlight build 202612041320 |
