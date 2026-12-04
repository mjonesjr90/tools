import CoreGraphics

/// How many pixels to ask the agent for (docs/M4-DESIGN.md §6): one video pixel per device pixel
/// of the picture as it is shown, and more when the viewer zooms in, up to the Mac's own pixels.
public enum VideoSizePolicy {
    /// The zoom levels a stream is sized for. A zoom above the last asks for the Mac's native size.
    public static let zoomSteps: [CGFloat] = [1, 1.5, 2]

    /// The step a zoom is served with: the nearest of `zoomSteps`; `nil` (native) above the last.
    public static func step(forZoom zoom: CGFloat) -> CGFloat? {
        guard let last = zoomSteps.last, zoom <= last else { return nil }
        return zoomSteps.min { abs($0 - zoom) < abs($1 - zoom) } ?? 1
    }

    /// The box to put in `StartVideo.maxWidth` / `maxHeight`: even numbers.
    ///
    /// With the Mac's native size known (`VideoConfig.nativeWidth` / `nativeHeight`) the box is
    /// the picture itself: the display aspect-fitted into the view, in device pixels, times the
    /// zoom step, and never more than native. Without it (the first request, or an agent that
    /// does not say) the box is the view's pixels with the long side as the width, as before M4.
    /// - Parameters:
    ///   - viewSize: The view the picture is drawn in, in points.
    ///   - screenScale: Device pixels per point (`UIScreen.nativeScale`).
    ///   - zoom: `ViewportMapping.zoom`.
    ///   - cap: Never more than this, long side × short side.
    public static func box(
        viewSize: CGSize, screenScale: CGFloat, zoom: CGFloat, native: (width: Int, height: Int)?,
        cap: (width: Int, height: Int) = (3840, 2160)
    ) -> (maxWidth: Int, maxHeight: Int) {
        let scale = screenScale > 0 && screenScale.isFinite ? screenScale : 1
        var width = max(viewSize.width, 1) * scale
        var height = max(viewSize.height, 1) * scale
        let step = step(forZoom: zoom)
        if let native, native.width > 0, native.height > 0 {
            // The picture: the Mac's display aspect-fitted into the view.
            let fit = min(width / CGFloat(native.width), height / CGFloat(native.height))
            let factor = step.map { min(fit * $0, 1) } ?? 1
            width = CGFloat(native.width) * factor
            height = CGFloat(native.height) * factor
        } else {
            // Mac displays are wider than tall; the agent fits its picture into this.
            (width, height) = (max(width, height), min(width, height))
            let factor = step ?? zoomSteps.last ?? 1
            width *= factor
            height *= factor
        }
        // The cap applies to the long and the short side, whichever way the picture lies.
        let long = max(width, height)
        let short = min(width, height)
        let shrink = min(1, CGFloat(max(cap.width, cap.height)) / long, CGFloat(min(cap.width, cap.height)) / short)
        // Up to the next even number, so the picture is never a pixel short (less a hair, for
        // sizes that are even already but for rounding error).
        func even(_ value: CGFloat) -> Int {
            let halves = value * shrink / 2 - 0.001
            return halves.isFinite ? max(Int(halves.rounded(.up)) * 2, 2) : 2
        }
        return (even(width), even(height))
    }
}
