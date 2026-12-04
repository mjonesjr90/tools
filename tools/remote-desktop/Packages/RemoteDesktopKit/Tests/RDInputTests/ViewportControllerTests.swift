import CoreGraphics
import Testing
@testable import RDInput

@Suite struct ViewportControllerTests {
    /// A 2:1 picture in a 1000 × 700 view: fitted it is 1000 × 500, with 100 pt bands above and below.
    static func controller() -> ViewportController {
        var controller = ViewportController()
        controller.setSizes(video: CGSize(width: 2000, height: 1000), view: CGSize(width: 1000, height: 700))
        return controller
    }

    static func near(_ a: CGFloat, _ b: CGFloat) -> Bool { abs(a - b) < 0.0001 }

    /// The picture covers the view along an axis where it is larger, and is centred where it is smaller.
    static func withinLimits(_ controller: ViewportController) -> Bool {
        let rect = controller.mapping.pictureRect
        let view = controller.mapping.viewSize
        let x = rect.width > view.width ? rect.minX <= 0.0001 && rect.maxX >= view.width - 0.0001 : near(rect.midX, view.width / 2)
        let y = rect.height > view.height ? rect.minY <= 0.0001 && rect.maxY >= view.height - 0.0001 : near(rect.midY, view.height / 2)
        return x && y && controller.mapping.zoom >= 1 && controller.mapping.zoom <= controller.maxZoom
    }

    @Test func startsFittedAndDoesNothingWithoutSizes() {
        var empty = ViewportController()
        empty.pinch(scale: 2, anchor: CGPoint(x: 10, y: 10))
        empty.follow(x: 0, y: 0)
        #expect(empty.mapping == ViewportMapping() && !empty.isZoomed)

        let controller = Self.controller()
        #expect(controller.mapping.pictureRect == CGRect(x: 0, y: 100, width: 1000, height: 500))
        #expect(!controller.isZoomed)
    }

    @Test func aPinchKeepsThePointUnderTheFingersWhereItIs() {
        var controller = Self.controller()
        let anchor = CGPoint(x: 700, y: 300)
        let before = controller.mapping.normalizedClamped(fromView: anchor)
        controller.pinch(scale: 2, anchor: anchor)
        #expect(controller.mapping.zoom == 2 && controller.isZoomed)
        let after = controller.mapping.normalizedClamped(fromView: anchor)
        #expect(before?.x == after?.x && before?.y == after?.y)
        #expect(Self.withinLimits(controller))
        // In steps it ends in the same place as in one go. (Across, that is: the picture stays
        // centred up and down until it is taller than the view, which moves the point on the way.)
        var stepped = Self.controller()
        for _ in 0..<10 { stepped.pinch(scale: pow(2, 0.1), anchor: anchor) }
        #expect(Self.near(stepped.mapping.zoom, 2))
        #expect(Self.near(stepped.mapping.center.x, controller.mapping.center.x))
        #expect(Self.withinLimits(stepped))
    }

    @Test func theTranslationPansAlongWithTheFingers() {
        var controller = Self.controller()
        controller.pinch(scale: 2, anchor: CGPoint(x: 500, y: 350))
        let held = controller.mapping.normalizedClamped(fromView: CGPoint(x: 500, y: 350))
        // The fingers move 100 pt left and 50 up without changing their distance.
        controller.pinch(scale: 1, anchor: CGPoint(x: 400, y: 300), translation: CGSize(width: -100, height: -50))
        let now = controller.mapping.normalizedClamped(fromView: CGPoint(x: 400, y: 300))
        #expect(held?.x == now?.x && held?.y == now?.y)
    }

    @Test func zoomStaysBetweenOneAndTheMaximum() {
        var controller = Self.controller()
        controller.pinch(scale: 0.3, anchor: CGPoint(x: 100, y: 100))
        #expect(controller.mapping.zoom == 1)
        #expect(controller.mapping.center == CGPoint(x: 0.5, y: 0.5))
        controller.pinch(scale: 100, anchor: CGPoint(x: 100, y: 100))
        #expect(controller.mapping.zoom == 4)
        controller.maxZoom = 2
        #expect(controller.mapping.zoom == 2 && Self.withinLimits(controller))
        for bad in [CGFloat.nan, .infinity, 0, -1] { controller.pinch(scale: bad, anchor: .zero) }
        #expect(controller.mapping.zoom == 2)
    }

    @Test func noEmptyBandCanBeDraggedIn() {
        var controller = Self.controller()
        // At 1.2 the picture is 1200 × 600: wider than the view, still less tall.
        controller.pinch(scale: 1.2, anchor: CGPoint(x: 500, y: 350))
        controller.pinch(scale: 1, anchor: CGPoint(x: 900, y: 600), translation: CGSize(width: 5000, height: 5000))
        #expect(Self.near(controller.mapping.pictureRect.minX, 0))
        #expect(Self.near(controller.mapping.pictureRect.midY, 350))
        controller.pinch(scale: 1, anchor: CGPoint(x: 100, y: 100), translation: CGSize(width: -5000, height: -5000))
        #expect(Self.near(controller.mapping.pictureRect.maxX, 1000))
        #expect(Self.near(controller.mapping.pictureRect.midY, 350))
        // At 3 it is larger both ways: every edge stops at the view's edge.
        controller.pinch(scale: 2.5, anchor: CGPoint(x: 500, y: 350))
        controller.pinch(scale: 1, anchor: .zero, translation: CGSize(width: 9000, height: 9000))
        #expect(Self.near(controller.mapping.pictureRect.minX, 0) && Self.near(controller.mapping.pictureRect.minY, 0))
    }

    @Test func aBarelyZoomedPictureSnapsBackWhenTheFingersLift() {
        var controller = Self.controller()
        controller.pinch(scale: 1.05, anchor: CGPoint(x: 900, y: 300))
        controller.endGesture()
        #expect(controller.mapping.zoom == 1 && controller.mapping.center == CGPoint(x: 0.5, y: 0.5))
        controller.pinch(scale: 1.2, anchor: CGPoint(x: 900, y: 300))
        let kept = controller.mapping
        controller.endGesture()
        #expect(controller.mapping == kept)
        controller.reset()
        #expect(!controller.isZoomed && controller.mapping.pictureRect == CGRect(x: 0, y: 100, width: 1000, height: 500))
    }

    @Test func followPansJustEnoughToKeepThePointInside() {
        var controller = Self.controller()
        controller.pinch(scale: 4, anchor: CGPoint(x: 500, y: 350))
        // The centre of the picture is in the middle of the view: nothing to do.
        let centred = controller.mapping
        controller.follow(x: 0.5, y: 0.5)
        #expect(controller.mapping == centred)
        // A point off to the right comes to 44 pt inside the right edge, and no further.
        controller.follow(x: 0.8, y: 0.5)
        let point = controller.mapping.viewPoint(x: UInt16((0.8 * 65535).rounded()), y: 32768)
        #expect(abs(point.x - (1000 - 44)) < 0.1)
        #expect(Self.near(controller.mapping.center.y, 0.5))
        let settled = controller.mapping
        controller.follow(x: 0.8, y: 0.5)
        #expect(controller.mapping == settled)
        // A corner of the picture cannot come 44 pt inside: the picture's edge stops at the view's.
        controller.follow(x: 0, y: 0)
        #expect(Self.near(controller.mapping.pictureRect.minX, 0) && Self.near(controller.mapping.pictureRect.minY, 0))
        // Fitted, there is nowhere to pan.
        var fitted = Self.controller()
        fitted.follow(x: 1, y: 1)
        #expect(fitted.mapping.center == CGPoint(x: 0.5, y: 0.5))
    }

    @Test func newSizesKeepTheZoomAndTheLimits() {
        var controller = Self.controller()
        controller.pinch(scale: 2, anchor: CGPoint(x: 950, y: 600))
        let centre = controller.mapping.center
        // The phone turned: a tall view.
        controller.setSizes(video: CGSize(width: 2000, height: 1000), view: CGSize(width: 700, height: 1000))
        #expect(controller.mapping.zoom == 2)
        #expect(Self.near(controller.mapping.center.x, centre.x))
        #expect(Self.withinLimits(controller))
        // A new epoch with another picture size: only the aspect ratio matters.
        controller.setSizes(video: CGSize(width: 3024, height: 1964), view: CGSize(width: 700, height: 1000))
        #expect(controller.mapping.zoom == 2 && Self.withinLimits(controller))
    }

    @Test(arguments: 0..<30 as Range<UInt64>)
    func randomGesturesNeverLeaveTheLimits(seed: UInt64) {
        var generator = SystemRandomNumberGenerator()
        _ = seed
        var controller = Self.controller()
        for _ in 0..<200 {
            switch Int.random(in: 0..<5, using: &generator) {
            case 0, 1:
                controller.pinch(
                    scale: CGFloat.random(in: 0.5...2, using: &generator),
                    anchor: CGPoint(x: .random(in: -50...1050, using: &generator), y: .random(in: -50...750, using: &generator)),
                    translation: CGSize(width: .random(in: -300...300, using: &generator), height: .random(in: -300...300, using: &generator)))
            case 2: controller.follow(x: .random(in: 0...1, using: &generator), y: .random(in: 0...1, using: &generator))
            case 3: controller.endGesture()
            default:
                controller.setSizes(
                    video: CGSize(width: 2000, height: 1000),
                    view: CGSize(width: .random(in: 200...1200, using: &generator), height: .random(in: 200...1200, using: &generator)))
            }
            #expect(Self.withinLimits(controller))
        }
    }
}
