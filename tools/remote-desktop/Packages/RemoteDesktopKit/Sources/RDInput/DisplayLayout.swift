import CoreGraphics

/// One display in the Mac's global coordinate space: points, origin at the top-left of the main
/// display, y down (what `CGDisplayBounds` returns and what `CGEvent` positions use).
public struct DisplayInfo: Sendable, Equatable {
    public var id: UInt32
    public var bounds: CGRect

    public init(id: UInt32, bounds: CGRect) {
        self.id = id
        self.bounds = bounds
    }
}

/// The arrangement of the Mac's displays, and the conversions between wire coordinates
/// (normalized over one display) and global points.
public struct DisplayLayout: Sendable, Equatable {
    public var displays: [DisplayInfo]

    public init(displays: [DisplayInfo] = []) {
        self.displays = displays
    }

    /// How far inside the right and bottom edges a point is kept, so it cannot land on a neighbour.
    public static let edgeInset: CGFloat = 0.5

    public func bounds(of display: UInt32) -> CGRect? {
        displays.first { $0.id == display }?.bounds
    }

    /// The global point for a normalized position on `display`, or `nil` for an unknown display.
    /// `0` is the left/top edge itself; `65535` is kept `edgeInset` inside the right/bottom edge.
    public func point(normalizedX x: UInt16, y: UInt16, on display: UInt32) -> CGPoint? {
        guard let bounds = bounds(of: display), bounds.width > 0, bounds.height > 0 else { return nil }
        let point = CGPoint(
            x: bounds.minX + CGFloat(x) / 65535 * bounds.width, y: bounds.minY + CGFloat(y) / 65535 * bounds.height)
        return Self.clamp(point, to: bounds)
    }

    /// The display containing `point`, and the position normalized over it. `nil` if no display does.
    public func normalized(_ point: CGPoint) -> (display: UInt32, x: UInt16, y: UInt16)? {
        guard let display = displays.first(where: { $0.bounds.contains(point) }) else { return nil }
        let bounds = display.bounds
        guard bounds.width > 0, bounds.height > 0 else { return nil }
        func scale(_ value: CGFloat, _ extent: CGFloat) -> UInt16 {
            UInt16(max(0, min(65535, (value / extent * 65535).rounded())))
        }
        return (display.id, scale(point.x - bounds.minX, bounds.width), scale(point.y - bounds.minY, bounds.height))
    }

    /// The nearest point to `point` that is on `display`, or on any display when `display` is `nil`
    /// (or unknown). With no displays at all the point is returned unchanged.
    public func clamp(_ point: CGPoint, to display: UInt32?) -> CGPoint {
        if let display, let bounds = bounds(of: display) {
            return Self.clamp(point, to: bounds)
        }
        var best: (point: CGPoint, distance: CGFloat)?
        for info in displays {
            let candidate = Self.clamp(point, to: info.bounds)
            let dx = candidate.x - point.x
            let dy = candidate.y - point.y
            let distance = dx * dx + dy * dy
            if distance == 0 { return candidate }
            if best == nil || distance < best!.distance { best = (candidate, distance) }
        }
        return best?.point ?? point
    }

    private static func clamp(_ point: CGPoint, to bounds: CGRect) -> CGPoint {
        CGPoint(
            x: min(max(point.x, bounds.minX), max(bounds.minX, bounds.maxX - edgeInset)),
            y: min(max(point.y, bounds.minY), max(bounds.minY, bounds.maxY - edgeInset)))
    }
}
