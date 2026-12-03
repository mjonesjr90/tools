import CoreGraphics

/// Where the video picture sits inside the view that shows it, and the conversion between view
/// points and wire coordinates (normalized over the streamed display). Pure geometry: the picture
/// is the whole display, aspect-fitted, exactly like `AVLayerVideoGravity.resizeAspect`.
public struct ViewportMapping: Sendable, Equatable {
    /// The size of the video (any unit; only the aspect ratio matters).
    public var videoSize: CGSize
    /// The size of the view the video is drawn in, in points.
    public var viewSize: CGSize
    /// Magnification over aspect-fit. M4's pinch sets this; M2 leaves it at 1.
    public var zoom: CGFloat
    /// The point of the picture (0...1 on each axis) shown at the centre of the view.
    public var center: CGPoint

    public init(
        videoSize: CGSize = .zero, viewSize: CGSize = .zero, zoom: CGFloat = 1, center: CGPoint = CGPoint(x: 0.5, y: 0.5)
    ) {
        self.videoSize = videoSize
        self.viewSize = viewSize
        self.zoom = zoom
        self.center = center
    }

    /// False until both sizes are known; every conversion returns `nil` or `.zero` until then.
    public var isValid: Bool {
        videoSize.width > 0 && videoSize.height > 0 && viewSize.width > 0 && viewSize.height > 0 && zoom > 0
    }

    /// The rectangle the whole picture occupies, in view coordinates. With `zoom` above 1 it
    /// extends beyond the view.
    public var pictureRect: CGRect {
        guard isValid else { return .zero }
        let scale = min(viewSize.width / videoSize.width, viewSize.height / videoSize.height) * zoom
        let size = CGSize(width: videoSize.width * scale, height: videoSize.height * scale)
        return CGRect(
            x: viewSize.width / 2 - center.x * size.width, y: viewSize.height / 2 - center.y * size.height,
            width: size.width, height: size.height)
    }

    /// The wire position under a view point, or `nil` if the point is outside the picture.
    public func normalized(fromView point: CGPoint) -> (x: UInt16, y: UInt16)? {
        let rect = pictureRect
        guard rect.width > 0, rect.height > 0, point.x >= rect.minX, point.x <= rect.maxX, point.y >= rect.minY,
            point.y <= rect.maxY
        else { return nil }
        return normalizedClamped(fromView: point)
    }

    /// Like `normalized(fromView:)`, but a point outside the picture maps to the nearest edge
    /// (a drag that leaves the picture keeps tracking along its border). `nil` only when invalid.
    public func normalizedClamped(fromView point: CGPoint) -> (x: UInt16, y: UInt16)? {
        let rect = pictureRect
        guard rect.width > 0, rect.height > 0 else { return nil }
        func scale(_ value: CGFloat, _ extent: CGFloat) -> UInt16 {
            UInt16(max(0, min(65535, (value / extent * 65535).rounded())))
        }
        return (scale(point.x - rect.minX, rect.width), scale(point.y - rect.minY, rect.height))
    }

    /// The view point for a wire position: where M4 draws the cursor.
    public func viewPoint(x: UInt16, y: UInt16) -> CGPoint {
        let rect = pictureRect
        return CGPoint(x: rect.minX + CGFloat(x) / 65535 * rect.width, y: rect.minY + CGFloat(y) / 65535 * rect.height)
    }

    /// Video units per view point: converts a finger distance on the picture into a distance on the video.
    public var videoUnitsPerViewPoint: CGFloat {
        let rect = pictureRect
        return rect.width > 0 ? videoSize.width / rect.width : 1
    }
}
