import RDProtocol
import RDTransport
import SwiftUI

/// M1: one hardcoded host typed in by hand. M3 replaces this with the paired-hosts list.
struct HostsView: View {
    @AppStorage("rd.host") private var host = ""
    @AppStorage("rd.port") private var port = Int(Endpoint.defaultPort)
    @AppStorage("rd.fps30") private var lowFrameRate = false
    @State private var session = SessionModel()
    @State private var showingSession = false
    @Environment(\.scenePhase) private var scenePhase

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("Mac's MagicDNS name or 100.x address", text: $host)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .keyboardType(.URL)
                    TextField("Port", value: $port, format: .number.grouping(.never))
                        .keyboardType(.numberPad)
                } header: {
                    Text("Mac")
                } footer: {
                    Text("Turn on Listening in the agent's menu bar first.")
                }
                Section {
                    Toggle("30 fps (for cellular)", isOn: $lowFrameRate)
                }
                Section {
                    Button("Connect", systemImage: "play.display") {
                        connect()
                        showingSession = true
                    }
                    .disabled(host.trimmingCharacters(in: .whitespaces).isEmpty || !(1...65535).contains(port))
                }
                Section {
                    Text("Protocol v\(protocolVersion)")
                        .font(.footnote.monospaced())
                        .foregroundStyle(.secondary)
                }
                #if DEBUG
                IdentitySelfTestSection()
                #endif
            }
            .navigationTitle("Remote Desktop")
        }
        // Full screen, outside the NavigationStack's content, as PLAN §2.5 needs for the later ArrangementView.
        .fullScreenCover(isPresented: $showingSession, onDismiss: session.disconnect) {
            SessionView(model: session, reconnect: connect) {
                showingSession = false
            }
        }
        .onChange(of: scenePhase) { _, phase in
            switch phase {
            case .background: session.didEnterBackground()
            case .active: session.didBecomeActive(host: host, port: UInt16(port), fps: fps)
            default: break
            }
        }
    }

    private var fps: Int { lowFrameRate ? 30 : 60 }

    private func connect() {
        session.connect(host: host, port: UInt16(clamping: port), fps: fps)
    }
}

#Preview {
    HostsView()
}
