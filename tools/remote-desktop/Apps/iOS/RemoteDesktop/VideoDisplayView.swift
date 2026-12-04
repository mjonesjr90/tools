import AVFoundation
import SwiftUI
import UIKit

/// Hosts the session's `AVSampleBufferDisplayLayer` (M1-DESIGN §5.3). The layer belongs to
/// `SessionModel`, so frames keep flowing into the same layer across view updates.
///
/// The layer is framed to the picture (`ViewportMapping.pictureRect`), rounded to device pixels, so an
/// unzoomed picture that was streamed at the view's pixel size is shown 1:1, not resampled by half a pixel
/// (M4-DESIGN §6). Zoomed, the layer is larger than the view and clipped.
struct VideoDisplayView: UIViewRepresentable {
    let layer: AVSampleBufferDisplayLayer
    /// Where the picture goes, in this view's points. Empty: aspect-fit into the whole view.
    var pictureRect: CGRect = .zero

    func makeUIView(context: Context) -> HostView {
        HostView(videoLayer: layer)
    }

    func updateUIView(_ view: HostView, context: Context) {
        view.pictureRect = pictureRect
    }

    final class HostView: UIView {
        private let videoLayer: AVSampleBufferDisplayLayer
        var pictureRect: CGRect = .zero {
            didSet { if pictureRect != oldValue { placeLayer() } }
        }

        init(videoLayer: AVSampleBufferDisplayLayer) {
            self.videoLayer = videoLayer
            super.init(frame: .zero)
            backgroundColor = .black
            clipsToBounds = true
            // The layer has the picture's aspect ratio; this only matters for the moment between a new
            // `videoConfig` and its first frame.
            videoLayer.videoGravity = .resizeAspect
            layer.addSublayer(videoLayer)
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

        override func layoutSubviews() {
            super.layoutSubviews()
            placeLayer()
        }

        private func placeLayer() {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            videoLayer.frame = pictureRect.isEmpty ? bounds : Self.aligned(pictureRect, scale: traitCollection.displayScale)
            CATransaction.commit()
        }

        /// The rectangle with its origin and size on whole device pixels.
        static func aligned(_ rect: CGRect, scale: CGFloat) -> CGRect {
            guard scale > 0, rect.minX.isFinite, rect.minY.isFinite, rect.width.isFinite, rect.height.isFinite else {
                return rect
            }
            func pixels(_ value: CGFloat) -> CGFloat { (value * scale).rounded() / scale }
            return CGRect(x: pixels(rect.minX), y: pixels(rect.minY), width: pixels(rect.width), height: pixels(rect.height))
        }
    }
}
