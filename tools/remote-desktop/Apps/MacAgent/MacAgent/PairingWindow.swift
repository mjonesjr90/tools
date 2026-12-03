import AppKit
import SwiftUI

/// What the pairing window shows. Set only by `AgentController`.
enum PairingState: Equatable {
    /// A code is open. `text` is `PairingPayload.text` (the QR content and the "Copy Code" text).
    case offering(text: String, expires: Date, fingerprint: String)
    case paired(deviceName: String)
    /// Pairing can't start, e.g. not listening or no Tailscale address.
    case unavailable(String)
}

/// "Pair New Device…": QR code, countdown, New Code, Copy Code and the agent's short fingerprint.
/// Opening it starts a pairing offer; closing it cancels the offer.
struct PairingWindow: View {
    static let windowID = "pairing"

    let model: AgentModel
    let controller: AgentController
    @Environment(\.dismissWindow) private var dismissWindow
    @State private var copiedChangeCount: Int?

    var body: some View {
        VStack(spacing: 16) {
            switch model.pairing {
            case .offering(let text, let expires, let fingerprint):
                offering(text: text, expires: expires, fingerprint: fingerprint)
            case .paired(let name):
                ContentUnavailableView("Paired with \(name)", systemImage: "checkmark.circle.fill",
                                       description: Text("It can now connect while Listening is on."))
                    .task {
                        try? await Task.sleep(for: .seconds(2))
                        dismissWindow(id: Self.windowID)
                    }
            case .unavailable(let message):
                ContentUnavailableView("Can't Pair Now", systemImage: "exclamationmark.triangle",
                                       description: Text(message))
                Button("Try Again") { Task { await controller.beginPairing() } }
            case nil:
                ProgressView()
            }
        }
        .padding(24)
        .frame(width: 340)
        .fixedSize(horizontal: false, vertical: true)
        .task { await controller.beginPairing() }
        .onDisappear {
            clearCopiedCode()
            // Only this window's own offer: a reopened window may already have a new one.
            if case .offering(_, let expires, _) = model.pairing {
                Task { await controller.cancelPairing(expires: expires) }
            }
        }
        .onChange(of: model.pairing) { old, new in
            clearCopiedCode()
            // Disconnect All or Listening off closed the offer.
            if old != nil, new == nil { dismissWindow(id: Self.windowID) }
        }
    }

    @ViewBuilder
    private func offering(text: String, expires: Date, fingerprint: String) -> some View {
        Text("Scan with Remote Desktop on your iPhone or iPad")
            .font(.headline)
            .multilineTextAlignment(.center)
        QRCodeImage(text: text)
            .frame(width: 240, height: 240)
        TimelineView(.periodic(from: .now, by: 1)) { context in
            let remaining = max(0, Int(expires.timeIntervalSince(context.date).rounded(.up)))
            Text(remaining > 0 ? "Expires in \(remaining / 60):\(String(format: "%02d", remaining % 60))"
                               : "Code expired")
                .monospacedDigit()
                .foregroundStyle(remaining > 0 ? Color.secondary : Color.red)
                .onChange(of: remaining == 0) { _, expired in if expired { clearCopiedCode() } }
        }
        Text("This Mac: \(fingerprint)")
            .font(.caption.monospaced())
            .foregroundStyle(.secondary)
            .textSelection(.enabled)
        HStack {
            Button("Copy Code", systemImage: "doc.on.doc") { copy(text) }
                .help("For pasting into the app when the camera can't scan. Cleared from the clipboard when the code expires.")
            Button("New Code", systemImage: "arrow.clockwise") { Task { await controller.beginPairing() } }
                .keyboardShortcut(.defaultAction)
        }
    }

    private func copy(_ text: String) {
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.setString(text, forType: .string)
        copiedChangeCount = pasteboard.changeCount
    }

    /// Owner decision M3 Q5: Copy Code ships in release, so the code must not outlive its offer on the
    /// clipboard. Clear it only if the clipboard still holds what we put there.
    private func clearCopiedCode() {
        guard let count = copiedChangeCount else { return }
        copiedChangeCount = nil
        if NSPasteboard.general.changeCount == count {
            NSPasteboard.general.clearContents()
        }
    }
}
