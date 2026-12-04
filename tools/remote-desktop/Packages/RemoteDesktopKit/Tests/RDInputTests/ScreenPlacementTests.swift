import CoreGraphics
import Testing
@testable import RDInput

/// The panes are the ones measured on the iPhone Duo simulator (docs/M5-DESIGN.md §2 and §3.1).
@Suite struct ScreenPlacementTests {
    /// The owner's Mac: 3024 × 1964.
    static let mac: CGFloat = 3024.0 / 1964.0

    private static func place(
        _ width: CGFloat, _ height: CGFloat, top: CGFloat = 0, left: CGFloat = 0, bottom: CGFloat = 0, right: CGFloat = 0,
        occlusions: [CGRect] = [], aspect: CGFloat = mac
    ) -> (rect: CGRect, picture: CGRect) {
        let rect = ScreenPlacement.contentRect(
            bounds: CGSize(width: width, height: height),
            insets: .init(top: top, left: left, bottom: bottom, right: right), occlusions: occlusions, aspect: aspect)
        return (rect, ScreenPlacement.pictureRect(in: rect, aspect: aspect))
    }

    private static func near(_ value: CGFloat, _ expected: CGFloat) -> Bool { abs(value - expected) < 0.6 }

    @Test func outerPortraitStaysBesideTheVerticalBar() {
        let placed = Self.place(466, 678, top: 82, bottom: 34, right: 84)
        #expect(placed.rect == CGRect(x: 0, y: 0, width: 382, height: 678))
        #expect(Self.near(placed.picture.width, 382) && Self.near(placed.picture.height, 248.1))
    }

    @Test func outerLandscapeClearsTheLeadingBarAndTheTitle() {
        let placed = Self.place(678, 466, top: 82, left: 84, bottom: 34)
        #expect(placed.rect == CGRect(x: 84, y: 82, width: 594, height: 384))
        #expect(Self.near(placed.picture.width, 591.3) && Self.near(placed.picture.height, 384))
        #expect(placed.picture.minX >= 84)
    }

    @Test func openLandscapeClearsTheTrailingBarAndTheTitle() {
        let placed = Self.place(951, 669, top: 82, bottom: 34, right: 84)
        #expect(placed.rect == CGRect(x: 0, y: 82, width: 867, height: 587))
        #expect(Self.near(placed.picture.width, 867) && Self.near(placed.picture.height, 563.1))
    }

    @Test func openPortraitUsesTheWholePane() {
        let placed = Self.place(669, 951, top: 82, bottom: 34)
        #expect(placed.rect == CGRect(x: 0, y: 0, width: 669, height: 951))
        #expect(Self.near(placed.picture.height, 434.5) && placed.picture.minY > 82)
    }

    @Test func laptopPaneUnderTheControlRow() {
        let placed = Self.place(669, 455.5, top: DeckLayout.Metrics().controlRowHeight)
        #expect(placed.rect == CGRect(x: 0, y: 36, width: 669, height: 419.5))
        #expect(Self.near(placed.picture.width, 645.9) && Self.near(placed.picture.height, 419.5))
        // A 16:10 Mac fills the width.
        let wide = Self.place(669, 455.5, top: 36, aspect: 1.6)
        #expect(Self.near(wide.picture.width, 669) && Self.near(wide.picture.height, 418.1))
        #expect(wide.picture.minY >= 36)
    }

    @Test func laptopPaneUnderTheSystemBar() {
        let placed = Self.place(669, 455.5, top: 82)
        #expect(placed.rect == CGRect(x: 0, y: 82, width: 669, height: 373.5))
        #expect(Self.near(placed.picture.width, 575.1))
    }

    @Test func bookPaneUsesTheWholePane() {
        let placed = Self.place(455.5, 669, top: 82, bottom: 34)
        #expect(placed.rect == CGRect(x: 0, y: 0, width: 455.5, height: 669))
        #expect(Self.near(placed.picture.height, 295.8))
    }

    @Test func noInsetsIsThePane() {
        #expect(Self.place(402, 874).rect == CGRect(x: 0, y: 0, width: 402, height: 874))
    }

    @Test func theBottomBandIsNotKeptClear() {
        // Landscape phone: the picture reaches the bottom edge, under the home indicator.
        let placed = Self.place(874, 402, bottom: 21)
        #expect(placed.rect == CGRect(x: 0, y: 0, width: 874, height: 402))
    }

    @Test func anActiveOcclusionIsAvoidedWhenAnInsetHelps() {
        // Portrait: the centred picture clears the top band but lies under a camera at the left edge.
        // Below the band it sits lower and clears the camera too.
        let camera = CGRect(x: 0, y: 280, width: 30, height: 30)
        #expect(Self.place(400, 800, top: 100).rect == CGRect(x: 0, y: 0, width: 400, height: 800))
        let placed = Self.place(400, 800, top: 100, occlusions: [camera])
        #expect(placed.rect == CGRect(x: 0, y: 100, width: 400, height: 700))
        #expect(!placed.picture.intersects(camera))
        // An empty occlusion is no occlusion.
        #expect(Self.place(600, 400, occlusions: [.zero]).rect == CGRect(x: 0, y: 0, width: 600, height: 400))
    }

    @Test func nothingFitsFallsBackToTheInsetPane() {
        // An occlusion in the middle cannot be avoided.
        let placed = Self.place(600, 400, top: 50, left: 10, right: 30, occlusions: [CGRect(x: 280, y: 200, width: 40, height: 40)])
        #expect(placed.rect == CGRect(x: 10, y: 50, width: 560, height: 350))
    }

    @Test func unusableInputDoesNotTrap() {
        #expect(Self.place(600, 400, top: 50, aspect: 0).rect == CGRect(x: 0, y: 50, width: 600, height: 350))
        #expect(Self.place(600, 400, top: 50, aspect: .nan).rect == CGRect(x: 0, y: 50, width: 600, height: 350))
        #expect(Self.place(0, 0, top: 50, left: 20).rect == .zero)
        #expect(Self.place(100, 30, top: 50, left: 80, right: 80).rect.width == 0)
        #expect(ScreenPlacement.pictureRect(in: .zero, aspect: 1.5) == .zero)
    }
}
