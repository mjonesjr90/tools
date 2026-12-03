import RDProtocol
import RDTransport
import SwiftUI

/// Menu-bar-only agent (`LSUIElement`). Capture and encode arrive with M1 steps 16–17, input in M2.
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
    }

    var body: some Scene {
        MenuBarExtra("Remote Desktop", systemImage: menuSymbol) {
            AgentMenu(model: model, controller: controller)
        }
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

    var body: some View {
        Text(model.statusLine)
        if let lastEvent = model.lastEvent {
            Text(lastEvent)
        }
        Toggle("Listening (no authentication until M3)", isOn: isListening)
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
        Divider()
        Button("Quit Remote Desktop Agent") {
            NSApplication.shared.terminate(nil)
        }
        .keyboardShortcut("q")
    }
}
