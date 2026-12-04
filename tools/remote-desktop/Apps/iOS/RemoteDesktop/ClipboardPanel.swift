import RDProtocol
import SwiftUI
import UniformTypeIdentifiers

/// The session's Clipboard control (M7-DESIGN §4.4): an image-labelled button, so the toolbar can put it in either
/// bar, that opens the clipboard panel in a popover. Its own view: it reads the clipboard's state in its own body,
/// so a clipboard event redraws only this button, not the session view and its toolbar.
struct ClipboardControl: View {
    let clipboard: SessionClipboard
    @State private var showsPanel = false

    var body: some View {
        // Filled while this device has something the Mac has not had from it (the design's dot).
        Button("Clipboard", systemImage: clipboard.hasNewLocal ? "clipboard.fill" : "clipboard") {
            clipboard.refresh()
            showsPanel = true
        }
        .accessibilityValue(clipboard.hasNewLocal ? Text("New clipboard to send") : Text(""))
        .popover(isPresented: $showsPanel) {
            ClipboardPanel(clipboard: clipboard)
                .presentationCompactAdaptation(.popover)
                // Opaque: iOS only trusts the Paste button on a solid background; on see-through glass it falls
                // back to the *Allow Paste* question (device test, M7 step 8).
                .presentationBackground(Color(uiColor: .systemBackground))
        }
    }
}

/// The panel: the system Paste button (never prompts), *Get Mac Clipboard*, and one status line.
struct ClipboardPanel: View {
    let clipboard: SessionClipboard
    @AppStorage(SessionSettings.clipboardPasteOnMacKey) private var pasteOnMac = true

    private static let pasteTypes: [UTType] = [.utf8PlainText, .plainText, .rtf, .png, .jpeg, .image]

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            if let problem = clipboard.agentProblem {
                Label(problem, systemImage: "exclamationmark.triangle")
                    .font(.footnote)
                    .foregroundStyle(.orange)
            }
            HStack(spacing: 12) {
                PasteButton(supportedContentTypes: Self.pasteTypes) { providers in
                    // The system calls this on the main thread.
                    MainActor.assumeIsolated { clipboard.sendPasted(providers) }
                }
                .labelStyle(.titleAndIcon)
                .disabled(clipboard.isBusy || clipboard.agentStatus?.canWrite == false)
                Text(pasteOnMac ? "Paste this device's clipboard at the Mac's cursor" : "Send this device's clipboard to the Mac")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Toggle("Also Press ⌘V on the Mac", isOn: $pasteOnMac)
                .font(.footnote)
            Button("Get Mac Clipboard", systemImage: "arrow.down.doc", action: clipboard.requestMacClipboard)
                .buttonStyle(.bordered)
                .disabled(clipboard.agentStatus?.canRead == false)
            if let note = clipboard.note {
                Label {
                    Text("\(note.text) · \(note.date, format: .dateTime.hour().minute())")
                } icon: {
                    Image(systemName: note.systemImage)
                }
                .font(.footnote)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding()
        .frame(width: 320, alignment: .leading)
    }
}
