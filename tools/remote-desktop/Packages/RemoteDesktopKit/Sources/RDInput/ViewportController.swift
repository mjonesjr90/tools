import CoreGraphics

/// Pinch-zoom and panning of the picture (docs/M4-DESIGN.md §7): owns a `ViewportMapping` and
/// keeps it inside its limits. Pure geometry; the view feeds it gestures and reads `mapping`.
///
/// The limits: zoom stays in `1…maxZoom`; along an axis where the picture is larger than the view
/// it always covers the view (no empty band can be dragged in); along an axis where it is smaller
/// it stays centred.
public struct ViewportController: Sendable, Equatable {
    public private(set) var mapping = ViewportMapping()
    public var maxZoom: CGFloat = 4 {
        didSet {
            maxZoom = max(maxZoom, 1)
            mapping.zoom = min(mapping.zoom, maxZoom)
            clampCenter()
        }
    }
    /// At the end of a gesture a zoom below this goes back to 1.
    public var snapZoom: CGFloat = 1.08

    public init() {}

    /// The video's or the view's size changed (a new epoch, a rotation). The zoom stays, and so
    /// does the point of the picture at the centre, as far as the limits allow.
    public mutating func setSizes(video: CGSize, view: CGSize) {
        mapping.videoSize = video
        mapping.viewSize = view
        clampCenter()
    }

    /// One step of a pinch, as `TrackpadOutput.pinch` reports it.
    /// - Parameters:
    ///   - scale: The zoom changes by this factor.
    ///   - anchor: The view point that is being looked at: the fingers' centroid now, or the
    ///     cursor. What was under it (before `translation`) stays under it.
    ///   - translation: How far the fingers' centroid moved in this step; pans the picture along.
    ///     `.zero` to zoom about a fixed point.
    public mutating func pinch(scale: CGFloat, anchor: CGPoint, translation: CGSize = .zero) {
        guard mapping.isValid, scale.isFinite, scale > 0 else { return }
        let before = mapping.pictureRect
        guard before.width > 0, before.height > 0 else { return }
        // The point of the picture (0…1) that was under the fingers.
        let held = CGPoint(
            x: (anchor.x - translation.width - before.minX) / before.width,
            y: (anchor.y - translation.height - before.minY) / before.height)
        mapping.zoom = min(max(mapping.zoom * scale, 1), maxZoom)
        let size = pictureSize
        mapping.center = CGPoint(
            x: held.x - (anchor.x - mapping.viewSize.width / 2) / size.width,
            y: held.y - (anchor.y - mapping.viewSize.height / 2) / size.height)
        clampCenter()
    }

    /// The fingers lifted. A picture that is barely zoomed goes back to fitting the view.
    public mutating func endGesture() {
        if mapping.zoom < snapZoom { reset() }
    }

    /// Pans just enough to keep a point of the picture (normalized 0…1, the cursor) at least
    /// `margin` view points inside the view. Call every display frame in trackpad mode; does
    /// nothing while the point is already inside.
    public mutating func follow(x: Double, y: Double, margin: CGFloat = 44) {
        guard mapping.isValid else { return }
        let rect = mapping.pictureRect
        guard rect.width > 0, rect.height > 0 else { return }
        func shift(_ position: CGFloat, _ extent: CGFloat) -> CGFloat {
            // A margin that would leave no room in a small view shrinks.
            let margin = min(max(margin, 0), extent / 2)
            if position < margin { return position - margin }
            if position > extent - margin { return position - (extent - margin) }
            return 0
        }
        let dx = shift(rect.minX + CGFloat(x) * rect.width, mapping.viewSize.width)
        let dy = shift(rect.minY + CGFloat(y) * rect.height, mapping.viewSize.height)
        guard dx != 0 || dy != 0 else { return }
        mapping.center.x += dx / rect.width
        mapping.center.y += dy / rect.height
        clampCenter()
    }

    /// Back to the whole picture, fitted.
    public mutating func reset() {
        mapping.zoom = 1
        mapping.center = CGPoint(x: 0.5, y: 0.5)
    }

    public var isZoomed: Bool { mapping.zoom > 1 }

    /// The picture's size in view points at the current zoom.
    private var pictureSize: CGSize { mapping.pictureRect.size }

    private mutating func clampCenter() {
        guard mapping.isValid else { return }
        let size = pictureSize
        func clamp(_ center: CGFloat, _ picture: CGFloat, _ view: CGFloat) -> CGFloat {
            guard picture > view, picture > 0 else { return 0.5 }
            let half = view / 2 / picture
            return min(max(center, half), 1 - half)
        }
        mapping.center = CGPoint(
            x: clamp(mapping.center.x, size.width, mapping.viewSize.width),
            y: clamp(mapping.center.y, size.height, mapping.viewSize.height))
    }
}
