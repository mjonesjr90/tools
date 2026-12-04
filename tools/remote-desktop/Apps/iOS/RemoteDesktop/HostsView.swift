import RDProtocol
import RDSecurity
import RDTransport
import SwiftUI

/// The paired Macs (M3-DESIGN §7.2). Tap to connect, Add Mac to pair, swipe to forget.
struct HostsView: View {
    @State private var store: HostStore
    @AppStorage(SessionSettings.lowFrameRateKey) private var lowFrameRate = false
    @AppStorage(SessionSettings.h264OnlyKey) private var h264Only = false
    @AppStorage(SessionSettings.cellularLimitKey) private var cellularLimit = SessionSettings.CellularLimit.mbit8
    @AppStorage(SessionSettings.clipboardFromMacKey) private var clipboardFromMac = true
    @AppStorage(SessionSettings.clipboardAutoSendKey) private var clipboardAutoSend = false
    @AppStorage(SessionSettings.clipboardCellularImagesKey)
    private var clipboardCellularImages = SessionSettings.CellularClipboardImages.mib1
    @AppStorage(SessionSettings.clipboardAutoSendNoteShownKey) private var autoSendNoteShown = false
    @State private var showsAutoSendNote = false
    @State private var session = SessionModel()
    @State private var showingSession = false
    @State private var addingHost = false
    @State private var forgetting: PairedHost?
    #if DEBUG
    @State private var startedDemo = false
    #endif
    @Environment(\.scenePhase) private var scenePhase

    init(store: HostStore = HostStore()) {
        _store = State(initialValue: store)
    }

    var body: some View {
        NavigationStack {
            List {
                if let error = store.loadError {
                    Section {
                        Label(error, systemImage: "exclamationmark.triangle")
                            .foregroundStyle(.red)
                    }
                }
                Section {
                    ForEach(store.hosts) { host in
                        Button { connect(to: host) } label: { HostRow(host: host) }
                            .swipeActions {
                                Button("Forget", systemImage: "trash", role: .destructive) { forgetting = host }
                            }
                    }
                } footer: {
                    if !store.hosts.isEmpty {
                        Text("Tap a Mac to connect. Its agent must be listening and on your tailnet.")
                    }
                }
                Section {
                    Toggle("30 fps (for cellular)", isOn: $lowFrameRate)
                    Toggle("H.264 Only", isOn: $h264Only)
                    Picker("Cellular Limit", selection: $cellularLimit) {
                        ForEach(SessionSettings.CellularLimit.allCases) { Text($0.title).tag($0) }
                    }
                } header: {
                    Text("Video")
                } footer: {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("On cellular the picture uses at most the limit; in Low Data Mode, 1.5 Mbit/s.")
                        Text(SessionSettings.canDecodeHEVC
                             ? "HEVC is used when the Mac can send it. H.264 only is for comparing, or if the picture breaks up."
                             : "This device has no HEVC hardware decoder, so it always uses H.264.")
                        Text("Protocol v\(protocolVersion)")
                            .font(.footnote.monospaced())
                    }
                }
                Section {
                    Toggle("Receive Mac Copies", isOn: $clipboardFromMac)
                    Toggle("Send Automatically on Return", isOn: $clipboardAutoSend)
                    Picker("Images on Cellular", selection: $clipboardCellularImages) {
                        ForEach(SessionSettings.CellularClipboardImages.allCases) { Text($0.title).tag($0) }
                    }
                } header: {
                    Text("Clipboard")
                } footer: {
                    Text("What you copy on the Mac during a session arrives here by itself. To send this device's clipboard, use Paste in the session's clipboard panel, or have it sent when you come back to the app. In Low Data Mode only text travels.")
                }
                #if DEBUG
                IdentitySelfTestSection()
                #endif
            }
            .overlay {
                if store.hosts.isEmpty && store.loadError == nil {
                    ContentUnavailableView {
                        Label("No Macs Yet", systemImage: "desktopcomputer")
                    } description: {
                        Text("On your Mac, choose Pair New Device… in the Remote Desktop menu, then tap Add Mac and scan the code.")
                    } actions: {
                        Button("Add Mac") { addingHost = true }
                            .buttonStyle(.borderedProminent)
                    }
                }
            }
            .navigationTitle("Remote Desktop")
            .toolbar {
                ToolbarItem(placement: .primaryAction) {
                    Button("Add Mac", systemImage: "plus") { addingHost = true }
                        .disabled(store.identity == nil)
                }
            }
        }
        .onChange(of: clipboardAutoSend) { _, isOn in
            // The first time only: why iOS will ask, and where to stop it asking.
            if isOn, !autoSendNoteShown {
                autoSendNoteShown = true
                showsAutoSendNote = true
            }
        }
        .alert("Allow Paste", isPresented: $showsAutoSendNote) {
            Button("Open Settings") {
                if let url = URL(string: UIApplication.openSettingsURLString) { UIApplication.shared.open(url) }
            }
            Button("Later", role: .cancel) {}
        } message: {
            Text("iOS asks before an app reads what other apps copied. To send without being asked each time, set Paste from Other Apps to Allow in Remote Desktop's settings.")
        }
        .sheet(isPresented: $addingHost) {
            AddHostView { payload in await store.pair(payload) }
        }
        .confirmationDialog("Forget \(forgetting?.name ?? "this Mac")?",
                            isPresented: Binding { forgetting != nil } set: { if !$0 { forgetting = nil } },
                            titleVisibility: .visible, presenting: forgetting) { host in
            Button("Forget", role: .destructive) { store.forget(host) }
        } message: { _ in
            Text("The Mac still lists this device until you revoke it in the Mac's menu under Paired Devices.")
        }
        // Full screen, outside the NavigationStack's content, as PLAN §2.5 needs for the later ArrangementView.
        .fullScreenCover(isPresented: $showingSession, onDismiss: session.disconnect) {
            SessionView(model: session, reconnect: session.reconnect) {
                showingSession = false
            }
        }
        .onAppear {
            session.onConnected = { [store] id in store.noteConnected(id) }
            session.onNeedsPairing = { [store] id in store.markNeedsPairing(id) }
            #if DEBUG
            // Once per launch: closing the demo goes back to the list.
            if SessionModel.launchesDemoSession, !startedDemo {
                startedDemo = true
                session.startDemo()
                showingSession = true
            }
            #endif
        }
        .onChange(of: scenePhase) { _, phase in
            switch phase {
            case .background: session.didEnterBackground()
            case .active: session.didBecomeActive()
            default: break
            }
        }
    }

    private func connect(to host: PairedHost) {
        guard let identity = store.identity else { return }
        session.connect(to: host, identity: identity.tls, fps: lowFrameRate ? 30 : 60)
        showingSession = true
    }
}

private struct HostRow: View {
    let host: PairedHost

    var body: some View {
        HStack {
            Image(systemName: "desktopcomputer")
                .font(.title2)
                .foregroundStyle(.tint)
            VStack(alignment: .leading, spacing: 2) {
                Text(host.name)
                    .foregroundStyle(.primary)
                Text(host.addresses.first ?? "")
                    .font(.footnote.monospaced())
                    .foregroundStyle(.secondary)
                Text(host.lastConnectedAt.map { "Connected \($0.formatted(.relative(presentation: .named)))" }
                     ?? "Never connected")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            if host.needsPairing {
                Text("Pair again")
                    .font(.caption.bold())
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background(.orange.opacity(0.2), in: .capsule)
                    .foregroundStyle(.orange)
            }
        }
    }
}

#Preview {
    HostsView(store: HostStore(previewHosts: []))
}
