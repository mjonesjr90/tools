import CoreGraphics
import Testing
@testable import RDInput

@Suite struct VideoSizePolicyTests {
    /// The MacBook's display in pixels.
    static let native = (width: 3024, height: 1964)
    /// The iPhone Duo's picture area in landscape, at 3 pixels per point.
    static let view = CGSize(width: 678, height: 440.4)

    @Test func zoomIsServedByTheNearestStepAndNativeAboveTheLast() {
        #expect(VideoSizePolicy.step(forZoom: 1) == 1)
        #expect(VideoSizePolicy.step(forZoom: 1.2) == 1)
        #expect(VideoSizePolicy.step(forZoom: 1.3) == 1.5)
        #expect(VideoSizePolicy.step(forZoom: 1.7) == 1.5)
        #expect(VideoSizePolicy.step(forZoom: 1.8) == 2)
        #expect(VideoSizePolicy.step(forZoom: 2) == 2)
        #expect(VideoSizePolicy.step(forZoom: 2.01) == nil)
        #expect(VideoSizePolicy.step(forZoom: 4) == nil)
    }

    @Test func unzoomedTheBoxIsThePictureInDevicePixels() {
        // 2034 px wide: the display's 3024 × 1964 fitted, as the agent will compute it too.
        let box = VideoSizePolicy.box(viewSize: Self.view, screenScale: 3, zoom: 1, native: Self.native)
        #expect(box.maxWidth == 2034 && box.maxHeight == 1322)
        // A taller view shows the same picture: the same box.
        let tall = VideoSizePolicy.box(viewSize: CGSize(width: 678, height: 900), screenScale: 3, zoom: 1, native: Self.native)
        #expect(tall.maxWidth == 2034 && tall.maxHeight == 1322)
        // Portrait: the picture is only as wide as the view, so far fewer pixels are asked for.
        let portrait = VideoSizePolicy.box(viewSize: CGSize(width: 440, height: 678), screenScale: 3, zoom: 1, native: Self.native)
        #expect(portrait.maxWidth == 1320 && portrait.maxHeight == 858)
    }

    @Test func zoomingAsksForMorePixelsUpToNative() {
        let half = VideoSizePolicy.box(viewSize: CGSize(width: 400, height: 300), screenScale: 2, zoom: 1.5, native: Self.native)
        #expect(half.maxWidth == 1200 && half.maxHeight == 780)
        let double = VideoSizePolicy.box(viewSize: CGSize(width: 400, height: 300), screenScale: 2, zoom: 2, native: Self.native)
        #expect(double.maxWidth == 1600 && double.maxHeight == 1040)
        // On the Duo 1.5 × 2034 is already more than the Mac has.
        let duo = VideoSizePolicy.box(viewSize: Self.view, screenScale: 3, zoom: 1.5, native: Self.native)
        #expect(duo.maxWidth == 3024 && duo.maxHeight == 1964)
        // Above the last step: native, whatever the view.
        let deep = VideoSizePolicy.box(viewSize: CGSize(width: 400, height: 300), screenScale: 2, zoom: 3, native: Self.native)
        #expect(deep.maxWidth == 3024 && deep.maxHeight == 1964)
    }

    @Test func theCapHoldsForLargeDisplaysEitherWayUp() {
        let wide = VideoSizePolicy.box(viewSize: Self.view, screenScale: 3, zoom: 4, native: (5120, 2880))
        #expect(wide.maxWidth == 3840 && wide.maxHeight == 2160)
        // A display turned on its side: the cap is on the long and the short side.
        let turned = VideoSizePolicy.box(viewSize: Self.view, screenScale: 3, zoom: 4, native: (2880, 5120))
        #expect(turned.maxWidth == 2160 && turned.maxHeight == 3840)
        let small = VideoSizePolicy.box(viewSize: Self.view, screenScale: 3, zoom: 4, native: Self.native, cap: (1920, 1080))
        #expect(small.maxWidth <= 1920 && small.maxHeight <= 1080 && small.maxWidth >= 1660)
    }

    @Test func withoutTheNativeSizeTheBoxIsTheViewLongSideFirst() {
        let landscape = VideoSizePolicy.box(viewSize: Self.view, screenScale: 3, zoom: 1, native: nil)
        #expect(landscape.maxWidth == 2034 && landscape.maxHeight == 1322)
        let portrait = VideoSizePolicy.box(viewSize: CGSize(width: 440.4, height: 678), screenScale: 3, zoom: 1, native: nil)
        #expect(portrait.maxWidth == 2034 && portrait.maxHeight == 1322)
        // Zoomed past the last step with nothing known: the last step, under the cap.
        let zoomed = VideoSizePolicy.box(viewSize: CGSize(width: 400, height: 300), screenScale: 2, zoom: 3.5, native: nil)
        #expect(zoomed.maxWidth == 1600 && zoomed.maxHeight == 1200)
        let capped = VideoSizePolicy.box(viewSize: Self.view, screenScale: 3, zoom: 2, native: nil)
        #expect(capped.maxWidth <= 3840 && capped.maxHeight <= 2160)
    }

    @Test func theNumbersAreAlwaysEvenAndPositive() {
        for width in stride(from: CGFloat(0), through: 500, by: 37.3) {
            for zoom in [CGFloat(1), 1.4, 2, 5] {
                for native in [Self.native, nil] {
                    let box = VideoSizePolicy.box(viewSize: CGSize(width: width, height: 211.7), screenScale: 3, zoom: zoom, native: native)
                    #expect(box.maxWidth >= 2 && box.maxHeight >= 2 && box.maxWidth % 2 == 0 && box.maxHeight % 2 == 0)
                }
            }
        }
        let odd = VideoSizePolicy.box(viewSize: CGSize(width: 100, height: 100), screenScale: 0, zoom: .nan, native: (0, 0))
        #expect(odd.maxWidth >= 2 && odd.maxHeight >= 2)
    }

    /// M5: the box for each pose of the iPhone Duo (docs/M5-DESIGN.md §3.1), from the content
    /// rectangle `ScreenPlacement` gives.
    @Test func theBoxFollowsTheDuoPoses() {
        let poses: [(view: CGSize, width: Int, height: Int)] = [
            (CGSize(width: 382, height: 678), 1146, 746),  // outer display, portrait
            (CGSize(width: 594, height: 384), 1774, 1152),  // outer display, landscape
            (CGSize(width: 867, height: 587), 2602, 1690),  // open flat, landscape
            (CGSize(width: 669, height: 951), 2008, 1304),  // open flat, portrait
            (CGSize(width: 669, height: 419.5), 1938, 1260),  // laptop, under the control row
            (CGSize(width: 455.5, height: 669), 1368, 888),  // book
        ]
        for pose in poses {
            let box = VideoSizePolicy.box(viewSize: pose.view, screenScale: 3, zoom: 1, native: Self.native)
            #expect(box.maxWidth == pose.width && box.maxHeight == pose.height, "\(pose.view)")
        }
    }
}
