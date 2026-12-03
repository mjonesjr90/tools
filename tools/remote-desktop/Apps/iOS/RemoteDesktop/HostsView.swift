import RDProtocol
import RDTransport
import SwiftUI

/// Saved Macs. M0 placeholder: the real list and QR pairing arrive in M1 and M3.
struct HostsView: View {
    var body: some View {
        NavigationStack {
            ContentUnavailableView {
                Label("No Macs Yet", systemImage: "desktopcomputer")
            } description: {
                Text("Pair a Mac running the Remote Desktop agent to control it over Tailscale.")
            } actions: {
                Text("Protocol v\(protocolVersion) · port \(Endpoint.defaultPort)")
                    .font(.footnote.monospaced())
                    .foregroundStyle(.secondary)
            }
            .navigationTitle("Macs")
        }
    }
}

#Preview {
    HostsView()
}
