import AppKit
import CoreImage
import CoreImage.CIFilterBuiltins
import SwiftUI

/// A crisp QR code for the pairing text. Black on white whatever the appearance, so phones scan it in dark mode too.
struct QRCodeImage: View {
    let text: String

    var body: some View {
        if let image = Self.render(text) {
            Image(nsImage: image)
                .interpolation(.none)
                .resizable()
                .scaledToFit()
                .padding(12)
                .background(.white, in: .rect(cornerRadius: 8))
                .accessibilityLabel("Pairing code")
        } else {
            ContentUnavailableView("No Code", systemImage: "qrcode")
        }
    }

    /// One pixel per module; the view scales it up without smoothing.
    static func render(_ text: String) -> NSImage? {
        let filter = CIFilter.qrCodeGenerator()
        filter.message = Data(text.utf8)
        filter.correctionLevel = "M"
        guard let output = filter.outputImage,
              let cgImage = CIContext().createCGImage(output, from: output.extent) else { return nil }
        return NSImage(cgImage: cgImage, size: output.extent.size)
    }
}

#Preview {
    QRCodeImage(text: "rdpair:1/example")
        .frame(width: 240, height: 240)
        .padding()
}
