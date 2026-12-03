import RDSecurity
import SwiftUI
import VisionKit

/// Live camera QR scanner (VisionKit `DataScannerViewController`). Calls `onResult` once for the first QR code
/// that is a Remote Desktop pairing code, or that claims to be one but can't be used (newer version, damaged).
/// Other QR codes are ignored.
struct QRScannerView: UIViewControllerRepresentable {
    let onResult: (Result<PairingPayload, PairingPayloadError>) -> Void

    /// False on the Simulator and on devices without the Neural Engine.
    @MainActor static var isSupported: Bool { DataScannerViewController.isSupported }
    /// False when camera access was denied or is restricted.
    @MainActor static var isAvailable: Bool { DataScannerViewController.isAvailable }

    func makeUIViewController(context: Context) -> DataScannerViewController {
        let scanner = DataScannerViewController(
            recognizedDataTypes: [.barcode(symbologies: [.qr])],
            qualityLevel: .balanced,
            recognizesMultipleItems: false,
            isHighFrameRateTrackingEnabled: false,
            isHighlightingEnabled: true)
        scanner.delegate = context.coordinator
        return scanner
    }

    func updateUIViewController(_ scanner: DataScannerViewController, context: Context) {
        context.coordinator.onResult = onResult
        if !scanner.isScanning, !context.coordinator.finished {
            try? scanner.startScanning()
        }
    }

    static func dismantleUIViewController(_ scanner: DataScannerViewController, coordinator: Coordinator) {
        scanner.stopScanning()
    }

    func makeCoordinator() -> Coordinator { Coordinator(onResult: onResult) }

    @MainActor
    final class Coordinator: NSObject, DataScannerViewControllerDelegate {
        var onResult: (Result<PairingPayload, PairingPayloadError>) -> Void
        var finished = false

        init(onResult: @escaping (Result<PairingPayload, PairingPayloadError>) -> Void) {
            self.onResult = onResult
        }

        func dataScanner(_ scanner: DataScannerViewController, didAdd addedItems: [RecognizedItem],
                         allItems: [RecognizedItem]) {
            guard !finished else { return }
            for item in addedItems {
                guard case .barcode(let barcode) = item, let text = barcode.payloadStringValue else { continue }
                do {
                    let payload = try PairingPayload(parsing: text)
                    finish(scanner, .success(payload))
                    return
                } catch .notAPairingCode {
                    continue
                } catch {
                    finish(scanner, .failure(error))
                    return
                }
            }
        }

        private func finish(_ scanner: DataScannerViewController,
                            _ result: Result<PairingPayload, PairingPayloadError>) {
            finished = true
            scanner.stopScanning()
            UINotificationFeedbackGenerator().notificationOccurred(result.isSuccess ? .success : .error)
            onResult(result)
        }
    }
}

private extension Result {
    var isSuccess: Bool { if case .success = self { true } else { false } }
}
