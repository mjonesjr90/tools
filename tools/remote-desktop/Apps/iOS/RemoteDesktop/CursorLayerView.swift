import ImageIO
import RDProtocol
import RDSession
import SwiftUI
import UIKit

/// The Mac's pointer, drawn on the phone when the stream leaves it out (M4-DESIGN §5.4): a layer over the
/// video, moved every display frame to the **predicted** position (`ClientSession.cursor`), so it follows the
/// finger without waiting for the picture. Draws nothing unless the current stream is local-cursor
/// (`ClientSession.isCursorLocal`): an agent from before M4 keeps the pointer in the video.
struct CursorLayerView: UIViewRepresentable {
    let model: SessionModel

    func makeUIView(context: Context) -> PointerView {
        PointerView(model: model)
    }

    func updateUIView(_ view: PointerView, context: Context) {
        view.model = model
    }

    final class PointerView: UIView {
        weak var model: SessionModel?
        private let pointer = CALayer()
        private lazy var ticker = FrameTicker { [weak self] in self?.place() }
        /// The decoded image of the shape last drawn; IDs can be reused for another image, so the shape is kept
        /// to compare.
        private var decoded: (shape: CursorShape, image: CGImage)?

        init(model: SessionModel) {
            self.model = model
            super.init(frame: .zero)
            isUserInteractionEnabled = false
            backgroundColor = .clear
            pointer.contentsGravity = .resize
            pointer.isHidden = true
            layer.addSublayer(pointer)
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

        override func didMoveToWindow() {
            super.didMoveToWindow()
            ticker.isRunning = window != nil
        }

        private func place() {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            defer { CATransaction.commit() }
            guard let model, let drawing = model.pointerDrawing else {
                pointer.isHidden = true
                return
            }
            let image = self.image(for: drawing.shape)
            // View points per Mac point; never so small that the pointer gets lost on a phone (§5.4).
            let scale = max(drawing.pictureScale, CursorLayerView.minimumScale)
            let pointsPerImagePixel = scale / CGFloat(image.pixelsPerPoint)
            let rect = drawing.pictureRect
            let at = CGPoint(x: rect.minX + CGFloat(drawing.cursor.x) * rect.width,
                             y: rect.minY + CGFloat(drawing.cursor.y) * rect.height)
            pointer.contents = image.image
            pointer.frame = CGRect(
                x: at.x - CGFloat(image.hotX) * pointsPerImagePixel, y: at.y - CGFloat(image.hotY) * pointsPerImagePixel,
                width: CGFloat(image.image.width) * pointsPerImagePixel,
                height: CGFloat(image.image.height) * pointsPerImagePixel)
            pointer.isHidden = false
        }

        private func image(for shape: CursorShape?) -> PointerImage {
            guard let shape else { return PointerImage.arrow }
            if let decoded, decoded.shape == shape {
                return PointerImage(image: decoded.image, hotX: shape.hotX, hotY: shape.hotY,
                                    pixelsPerPoint: shape.pixelsPerPoint)
            }
            guard let source = CGImageSourceCreateWithData(shape.png as CFData, nil),
                let image = CGImageSourceCreateImageAtIndex(source, 0, nil)
            else { return PointerImage.arrow }
            decoded = (shape, image)
            return PointerImage(image: image, hotX: shape.hotX, hotY: shape.hotY, pixelsPerPoint: shape.pixelsPerPoint)
        }
    }

    /// The pointer is never drawn smaller than this many view points per Mac point.
    static let minimumScale: CGFloat = 0.6

    struct PointerImage {
        var image: CGImage
        /// The hot spot, in image pixels.
        var hotX: Int
        var hotY: Int
        var pixelsPerPoint: Int

        /// The built-in arrow, for an unknown shape (ID 0, or one whose image did not arrive): the macOS arrow's
        /// outline at 2× (17 × 25 points, hot spot at the tip).
        static let arrow: PointerImage = {
            let renderer = UIGraphicsImageRenderer(size: CGSize(width: 17, height: 25), format: {
                let format = UIGraphicsImageRendererFormat()
                format.scale = 2
                format.opaque = false
                return format
            }())
            let image = renderer.image { _ in
                let path = UIBezierPath()
                path.move(to: CGPoint(x: 1.5, y: 1.5))
                path.addLine(to: CGPoint(x: 1.5, y: 19))
                path.addLine(to: CGPoint(x: 5.6, y: 15.2))
                path.addLine(to: CGPoint(x: 8.6, y: 22.2))
                path.addLine(to: CGPoint(x: 11.6, y: 20.9))
                path.addLine(to: CGPoint(x: 8.7, y: 14.1))
                path.addLine(to: CGPoint(x: 14.2, y: 14.1))
                path.close()
                path.lineJoinStyle = .round
                path.lineWidth = 1.5
                UIColor.white.setStroke()
                path.stroke()
                UIColor.black.setFill()
                path.fill()
            }
            // The tip, inside the white outline, at 2×.
            return PointerImage(image: image.cgImage!, hotX: 3, hotY: 3, pixelsPerPoint: 2)
        }()
    }
}

extension SessionModel {
    /// What the pointer layer needs for one frame, or `nil` when nothing is to be drawn.
    struct PointerDrawing {
        var cursor: ClientSession.CursorState
        /// `nil`: the built-in arrow.
        var shape: CursorShape?
        var pictureRect: CGRect
        /// View points per Mac point.
        var pictureScale: CGFloat
    }
}

#Preview("Arrow") {
    Image(uiImage: UIImage(cgImage: CursorLayerView.PointerImage.arrow.image, scale: 2, orientation: .up))
        .scaleEffect(4)
        .frame(width: 120, height: 140)
        .background(.gray)
}
