import RDSecurity
import SwiftUI
import UIKit

/// "Add Mac": scan the QR code from the agent's Pair New Device… window, or paste its code. Hands the code to
/// `pair`, which returns nil on success or a message to show.
struct AddHostView: View {
    let pair: (PairingPayload) async -> String?
    @Environment(\.dismiss) private var dismiss
    @State private var phase: Phase = .scanning
    /// Bumped to restart the scanner after an error.
    @State private var scannerID = 0

    enum Phase: Equatable {
        case scanning
        case pairing(String)
        case failed(String)
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: 20) {
                switch phase {
                case .scanning:
                    scanner
                case .pairing(let name):
                    Spacer()
                    ProgressView("Pairing with \(name)…")
                    Spacer()
                case .failed(let message):
                    Spacer()
                    ContentUnavailableView("Couldn't Pair", systemImage: "exclamationmark.triangle",
                                           description: Text(message))
                    Button("Try Again") {
                        scannerID += 1
                        phase = .scanning
                    }
                    .buttonStyle(.borderedProminent)
                    Spacer()
                }
                Button("Paste Code", systemImage: "doc.on.clipboard") { pasteCode() }
                    .disabled(isPairing)
                    .padding(.bottom)
            }
            .navigationTitle("Add Mac")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel", role: .cancel) { dismiss() }
                        .disabled(isPairing)
                }
            }
        }
        .interactiveDismissDisabled(isPairing)
        .task {
            #if DEBUG
            // Debug: `-rd.pair <code>` pairs without the camera (the Simulator has none).
            if let text = UserDefaults.standard.string(forKey: "rd.pair") { await handle(text: text) }
            #endif
        }
    }

    private var isPairing: Bool { if case .pairing = phase { true } else { false } }

    @ViewBuilder
    private var scanner: some View {
        if QRScannerView.isSupported && QRScannerView.isAvailable {
            QRScannerView { result in
                switch result {
                case .success(let payload): Task { await start(payload) }
                case .failure(let error): phase = .failed(Self.message(for: error))
                }
            }
            .id(scannerID)
            .clipShape(.rect(cornerRadius: 16))
            .padding(.horizontal)
            Text("On your Mac, choose Pair New Device… in the Remote Desktop menu, then point the camera at the code.")
                .font(.callout)
                .multilineTextAlignment(.center)
                .foregroundStyle(.secondary)
                .padding(.horizontal)
        } else {
            Spacer()
            ContentUnavailableView {
                Label("Camera Not Available", systemImage: "camera.slash")
            } description: {
                Text(QRScannerView.isSupported
                     ? "Allow camera access for Remote Desktop in Settings, or use Copy Code on the Mac and paste it here."
                     : "This device can't scan codes. Use Copy Code on the Mac and paste it here.")
            } actions: {
                if QRScannerView.isSupported, let url = URL(string: UIApplication.openSettingsURLString) {
                    Link("Open Settings", destination: url)
                }
            }
            Spacer()
        }
    }

    private func pasteCode() {
        guard let text = UIPasteboard.general.string else {
            phase = .failed("The clipboard has no text. Use Copy Code in the Mac's pairing window first.")
            return
        }
        Task { await handle(text: text) }
    }

    private func handle(text: String) async {
        do {
            await start(try PairingPayload(parsing: text))
        } catch {
            phase = .failed(Self.message(for: error))
        }
    }

    private func start(_ payload: PairingPayload) async {
        phase = .pairing(payload.agentName ?? payload.hostName ?? payload.address)
        if let message = await pair(payload) {
            phase = .failed(message)
        } else {
            dismiss()
        }
    }

    static func message(for error: PairingPayloadError) -> String {
        switch error {
        case .notAPairingCode: "That isn't a Remote Desktop pairing code."
        case .unsupportedVersion: "This code is from a newer version of the Mac agent. Update this app."
        case .invalid: "The code is damaged. Choose New Code on the Mac and try again."
        }
    }
}

#Preview {
    AddHostView { _ in
        try? await Task.sleep(for: .seconds(1))
        return "The code has expired."
    }
}
