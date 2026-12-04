import CoreGraphics

/// Where the Mac's picture goes inside the screen pane (docs/M5-DESIGN.md §3.1): as large as it
/// can be without lying under a toolbar, the status items or a camera.
public enum ScreenPlacement {
    /// A pane's safe-area insets, in its own points. `left` and `right` are physical sides: the
    /// caller resolves leading and trailing for the layout direction.
    public struct Insets: Sendable, Equatable {
        public var top: CGFloat
        public var left: CGFloat
        public var bottom: CGFloat
        public var right: CGFloat

        public init(top: CGFloat = 0, left: CGFloat = 0, bottom: CGFloat = 0, right: CGFloat = 0) {
            self.top = top
            self.left = left
            self.bottom = bottom
            self.right = right
        }

        public static let zero = Insets()
    }

    /// The rectangle the picture is aspect-fitted into, in the pane's points.
    ///
    /// The top, left and right inset bands and the occlusions are kept clear. The bottom band is
    /// not: it is the home indicator, which the picture may lie under. Of the pane, the pane less
    /// its side bands, less its top band, and less all three, the answer is the one whose
    /// centred, fitted picture is largest and touches none of them; if every one does, the last.
    /// - Parameters:
    ///   - bounds: The pane's size with the safe area ignored.
    ///   - insets: The pane's safe-area insets. A custom bar counts as an inset on its side.
    ///   - occlusions: Frames of the active occlusion regions, in the pane's coordinates.
    ///   - aspect: The picture's width over its height. Without a usable one the answer is the
    ///     pane less all three bands.
    public static func contentRect(bounds: CGSize, insets: Insets, occlusions: [CGRect] = [], aspect: CGFloat) -> CGRect {
        let width = max(bounds.width, 0)
        let height = max(bounds.height, 0)
        let top = min(max(insets.top, 0), height)
        let left = min(max(insets.left, 0), width)
        let right = min(max(insets.right, 0), width - left)
        let inset = CGRect(x: left, y: top, width: width - left - right, height: height - top)
        guard aspect > 0, aspect.isFinite, width > 0, height > 0 else { return inset }

        var keepOut = occlusions.filter { !$0.isEmpty }
        if top > 0 { keepOut.append(CGRect(x: 0, y: 0, width: width, height: top)) }
        if left > 0 { keepOut.append(CGRect(x: 0, y: 0, width: left, height: height)) }
        if right > 0 { keepOut.append(CGRect(x: width - right, y: 0, width: right, height: height)) }

        let candidates = [
            CGRect(x: 0, y: 0, width: width, height: height),
            CGRect(x: left, y: 0, width: width - left - right, height: height),
            CGRect(x: 0, y: top, width: width, height: height - top),
            inset,
        ]
        var best: (rect: CGRect, pictureWidth: CGFloat)?
        for candidate in candidates {
            let picture = pictureRect(in: candidate, aspect: aspect)
            guard !picture.isEmpty, !keepOut.contains(where: { touches(picture, $0) }) else { continue }
            if best.map({ picture.width > $0.pictureWidth + 0.01 }) ?? true { best = (candidate, picture.width) }
        }
        return best?.rect ?? inset
    }

    /// The picture, aspect-fitted and centred in `rect`.
    public static func pictureRect(in rect: CGRect, aspect: CGFloat) -> CGRect {
        guard aspect > 0, aspect.isFinite, rect.width > 0, rect.height > 0 else { return .zero }
        let width = min(rect.width, rect.height * aspect)
        let height = width / aspect
        return CGRect(x: rect.midX - width / 2, y: rect.midY - height / 2, width: width, height: height)
    }

    /// Overlapping by more than a rounding error; sharing an edge is not touching.
    private static func touches(_ a: CGRect, _ b: CGRect) -> Bool {
        let overlap = a.intersection(b)
        return !overlap.isNull && overlap.width > 0.01 && overlap.height > 0.01
    }
}
