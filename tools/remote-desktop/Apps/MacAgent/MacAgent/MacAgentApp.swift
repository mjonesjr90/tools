import RDProtocol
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
        let controller = AgentController(model: model)
        self.controller = controller
        // Off by default (no auth until M3). For local testing only: `-rd.listenAtLaunch YES`.
        if UserDefaults.standard.bool(forKey: "rd.listenAtLaunch") {
            Task { await controller.setListening(true) }
        }
        #if DEBUG
        if IdentitySelfTestRunner.isRequested {
            Task { await IdentitySelfTestRunner.run() }
        }
        if LoopbackSelfTest.isRequested {
            Task { await LoopbackSelfTest.run() }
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
            case .on, .starting: true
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

    var body: some View {
        Text(model.statusLine)
        if model.viewer != nil {
            Text(controlLine)
        }
        if let lastEvent = model.lastEvent {
            Text(lastEvent)
        }
        if let stats = model.stats {
            Text(stats)
        }
        Toggle("Listening (no authentication until M3)", isOn: isListening)
        Toggle("Allow Control", isOn: allowControl)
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
        if model.tailscaleAddresses.isEmpty {
            Text("No Tailscale address found")
        } else {
            ForEach(model.tailscaleAddresses, id: \.self) { address in
                Button("Copy \(address):\(Endpoint.defaultPort)") {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(address, forType: .string)
                }
            }
        }
        if let fingerprint = model.fingerprint {
            Text("Certificate \(fingerprint.prefix(16))…")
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
