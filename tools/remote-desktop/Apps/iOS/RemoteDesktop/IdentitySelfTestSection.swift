#if DEBUG
import RDSecurity
import RDSession
import SwiftUI

/// Debug only: loads (or creates) this device's identity and runs an in-process mutual-TLS handshake with it.
/// M3 go/no-go A. `-rd.identitySelfTest YES` runs it at launch.
struct IdentitySelfTestSection: View {
    @State private var result: String?
    @State private var running = false

    var body: some View {
        Section("Debug") {
            Button("Identity Self-Test", systemImage: "key.viewfinder") { Task { await run() } }
                .disabled(running)
            if let result {
                Text(result)
                    .font(.footnote.monospaced())
                    .textSelection(.enabled)
            }
        }
        .task {
            if UserDefaults.standard.bool(forKey: "rd.identitySelfTest") { await run() }
        }
    }

    private func run() async {
        running = true
        defer { running = false }
        do {
            let identity = try ClientIdentity.load()
            let report = await IdentitySelfTest.run(identity)
            result = "\(report.passed ? "PASS" : "FAIL") \(report.summary)"
        } catch {
            result = "FAIL load: \(error)"
        }
        print("IDENTITY \(result ?? "")")
    }
}
#endif
