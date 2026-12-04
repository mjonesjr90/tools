import RDProtocol
import RDSecurity
import RDTransport
import SwiftUI

/// Menu-bar-only agent (`LSUIElement`). Streams the screen (M1) and injects input (M2).
@main
struct MacAgentApp: App {
    @State private var model: AgentModel
    private let controller: AgentController

    init() {
        let model = AgentModel()
        _model = State(initialValue: model)
        let pasteboard = MacPasteboard(includesPrivateItems: ClipboardSettings.includesPrivateItems)
        let controller = AgentController(model: model, pasteboard: pasteboard)
        self.controller = controller
        // Owner decision M3 Q4: the remembered Listening switch, else on once a device is paired.
        // `-rd.listenAtLaunch YES` forces it on for testing.
        // `-rd.noListen YES` keeps a second copy (a test build next to the installed agent) off the port.
        if UserDefaults.standard.bool(forKey: "rd.noListen") {
        } else if UserDefaults.standard.bool(forKey: "rd.listenAtLaunch") {
            Task { await controller.setListening(true) }
        } else {
            Task { await controller.restoreListening() }
        }
        #if DEBUG
        if IdentitySelfTestRunner.isRequested {
            Task { await IdentitySelfTestRunner.run() }
        }
        if LoopbackSelfTest.isRequested {
            Task { await LoopbackSelfTest.run() }
        }
        // `-rd.clipboardSelfTest YES`: the clipboard scenario alone, on private pasteboards (M7).
        if ClipboardSelfTest.isRequested, !LoopbackSelfTest.isRequested {
            Task { await ClipboardSelfTest.run() }
        }
        // `-rd.cursorSelfTest YES`: logs what the cursor shape source sees for 4 s (M4 step 12).
        if UserDefaults.standard.bool(forKey: "rd.cursorSelfTest") {
            Task {
                let source = SystemCursorShapeSource()
                let log = SelfTestLog()
                var seen: Set<Data> = []
                for _ in 0..<40 {
                    if let image = source.currentCursor(), seen.insert(image.png).inserted {
                        log.write("cursor \(image.width)x\(image.height) hot=\(image.hotX),\(image.hotY) "
                                  + "@\(image.pixelsPerPoint)x png=\(image.png.count) B")
                    }
                    try? await Task.sleep(for: .milliseconds(100))
                }
                log.write("RESULT cursor shapes=\(seen.count)")
            }
        }
        if let mode = InputSelfTest.requestedMode {
            Task {
                try? await Task.sleep(for: .seconds(1))
                await InputSelfTest.run(mode)
            }
        }
        #endif
    }

    var body: some Scene {
        MenuBarExtra("Remote Desktop", systemImage: menuSymbol) {
            AgentMenu(model: model, controller: controller)
        }
        Window("Pair New Device", id: PairingWindow.windowID) {
            PairingWindow(model: model, controller: controller)
        }
        .windowResizability(.contentSize)
        .defaultLaunchBehavior(.suppressed)
        #if DEBUG
        Window("Loopback Viewer", id: LoopbackViewer.windowID) {
            LoopbackViewer()
        }
        // Debug only: `-rd.openLoopbackViewer YES` opens the viewer at launch and connects.
        .defaultLaunchBehavior(LoopbackViewer.openAtLaunch ? .presented : .suppressed)
        #endif
    }

    private var menuSymbol: String {
        if model.viewer != nil { return "rectangle.on.rectangle.circle.fill" }
        if case .on = model.listening { return "rectangle.on.rectangle.circle" }
        return "rectangle.on.rectangle"
    }
}

struct AgentMenu: View {
    let model: AgentModel
    let controller: AgentController
    @Environment(\.openWindow) private var openWindow

    private var controlLine: String {
        if !model.allowControl { return "View only (control switched off)" }
        if !model.accessibilityGranted { return "View only (Accessibility not granted)" }
        return model.secureInput ? "Control on · secure input active" : "Control on"
    }

    private var isListening: Binding<Bool> {
        Binding {
            switch model.listening {
            case .on, .starting, .waitingForTailscale: true
            case .off, .failed: false
            }
        } set: { on in
            Task { await controller.setListening(on) }
        }
    }

    private var allowControl: Binding<Bool> {
        Binding { model.allowControl } set: { on in
            model.allowControl = on
            Task { await controller.refreshInputStatus() }
        }
    }

    private var shareClipboard: Binding<Bool> {
        Binding { model.shareClipboard } set: { on in
            model.shareClipboard = on
            Task { await controller.setClipboardEnabled(on) }
        }
    }

    private var includePrivateItems: Binding<Bool> {
        Binding { model.clipboardIncludesPrivate } set: { on in
            model.clipboardIncludesPrivate = on
            controller.pasteboard.includesPrivateItems = on
        }
    }

    private var requireIdentityCheck: Binding<Bool> {
        Binding { model.requireIdentityCheck } set: { on in
            model.requireIdentityCheck = on
            Task { await controller.setRequireIdentityCheck(on) }
        }
    }

    private var canDisconnectAll: Bool {
        if model.viewer != nil || model.pairing != nil { return true }
        if case .off = model.listening { return false }
        return true
    }

    var body: some View {
        Text(model.statusLine)
        if model.viewer != nil {
            Text(controlLine)
        }
        if model.identityCheckUnavailable {
            Text("⚠︎ Identity check unavailable (tailscale whois could not run)")
        }
        if model.keyInSoftware {
            Text("⚠︎ Key stored in software, not the Secure Enclave")
        }
        if let lastEvent = model.lastEvent {
            Text(lastEvent)
        }
        if let stats = model.stats {
            Text(stats)
        }
        if let clipboard = model.clipboardLine {
            Text(clipboard)
        }
        Toggle("Listening", isOn: isListening)
        Toggle("Allow Control", isOn: allowControl)
        Toggle("Share Clipboard", isOn: shareClipboard)
        Toggle("Include Private Items in Clipboard", isOn: includePrivateItems)
            .disabled(!model.shareClipboard)
            .help("Passwords and other copies that apps mark as concealed or transient")
        Divider()
        Button("Pair New Device…") {
            NSApplication.shared.activate()
            openWindow(id: PairingWindow.windowID)
        }
        Menu("Paired Devices") {
            if model.pairedDevices.isEmpty {
                Text("None yet")
            }
            ForEach(model.pairedDevices) { device in
                Menu(device.name) {
                    Text(device.model)
                    Text("Paired \(device.pairedAt.formatted(date: .abbreviated, time: .shortened))")
                    Text("Last connected \(device.lastConnectedAt?.formatted(.relative(presentation: .named)) ?? "never")")
                    Text(device.fingerprint.shortDescription)
                    Divider()
                    Button("Revoke…") { confirmRevoke(device) }
                }
            }
        }
        Button("Disconnect All") { Task { await controller.disconnectAll() } }
            .disabled(!canDisconnectAll)
        Divider()
        Section("Permissions") {
            if model.screenRecordingGranted {
                Text("✓ Screen Recording")
            } else {
                Button("Grant Screen Recording…") { ScreenRecordingPermission.request() }
                Button("Relaunch After Granting Screen Recording") { ScreenRecordingPermission.relaunch() }
            }
            if model.accessibilityGranted {
                Text("✓ Accessibility (control)")
            } else {
                Button("Grant Accessibility…") {
                    AccessibilityPermission.request()
                    Task { await controller.refreshInputStatus() }
                }
            }
            if !model.screenRecordingGranted || !model.accessibilityGranted {
                Button("Show Agent in Finder") { AccessibilityPermission.revealApp() }
            }
        }
        Divider()
        Toggle("Require Tailscale Identity Check", isOn: requireIdentityCheck)
        Button("Show Connection Log") {
            NSWorkspace.shared.activateFileViewerSelecting([AgentController.connectionLogURL])
        }
        if let fingerprint = model.fingerprint {
            Text("This Mac: \(fingerprint)")
        }
        Text("Protocol v\(protocolVersion)")
        #if DEBUG
        Divider()
        Button("Open Loopback Viewer") {
            NSApplication.shared.activate()
            openWindow(id: LoopbackViewer.windowID)
        }
        #endif
        Divider()
        Button("Quit Remote Desktop Agent") {
            NSApplication.shared.terminate(nil)
        }
        .keyboardShortcut("q")
    }
}

private extension AgentMenu {
    func confirmRevoke(_ device: PairedDevice) {
        NSApplication.shared.activate()
        let alert = NSAlert()
        alert.messageText = "Revoke \(device.name)?"
        alert.informativeText = "It will be disconnected now and can't connect again until you pair it again."
        alert.alertStyle = .warning
        alert.addButton(withTitle: "Revoke")
        alert.addButton(withTitle: "Cancel")
        alert.buttons.first?.hasDestructiveAction = true
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        Task { await controller.revoke(device.fingerprint) }
    }
}
