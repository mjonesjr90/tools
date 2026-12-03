import RDProtocol
import RDTransport
import SwiftUI

/// Menu-bar-only agent (`LSUIElement`). Capture, encode and input injection arrive in M1–M2.
@main
struct MacAgentApp: App {
    var body: some Scene {
        MenuBarExtra("Remote Desktop", systemImage: "rectangle.on.rectangle") {
            AgentMenu()
        }
    }
}

struct AgentMenu: View {
    var body: some View {
        Text("Not listening")
        Text("Protocol v\(protocolVersion) · port \(Endpoint.defaultPort)")
        Divider()
        Button("Quit Remote Desktop Agent") {
            NSApplication.shared.terminate(nil)
        }
        .keyboardShortcut("q")
    }
}
