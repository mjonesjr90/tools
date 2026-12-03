import CoreGraphics
import Testing
@testable import RDInput

@Suite struct ViewportMappingTests {
    @Test func letterbox() throws {
        // A 16:10 video in a tall view: bars above and below.
        let mapping = ViewportMapping(videoSize: CGSize(width: 1920, height: 1200), viewSize: CGSize(width: 400, height: 800))
        #expect(mapping.pictureRect == CGRect(x: 0, y: 275, width: 400, height: 250))
        #expect(mapping.normalized(fromView: CGPoint(x: 200, y: 100)) == nil)
        #expect(mapping.normalized(fromView: CGPoint(x: 200, y: 600)) == nil)
        let corner = try #require(mapping.normalized(fromView: CGPoint(x: 0, y: 275)))
        #expect(corner == (0, 0))
        let far = try #require(mapping.normalized(fromView: CGPoint(x: 400, y: 525)))
        #expect(far == (65535, 65535))
        let middle = try #require(mapping.normalized(fromView: CGPoint(x: 100, y: 400)))
        #expect(middle.x == 16384 && middle.y == 32768)
    }

    @Test func pillarbox() throws {
        let mapping = ViewportMapping(videoSize: CGSize(width: 1000, height: 1000), viewSize: CGSize(width: 800, height: 400))
        #expect(mapping.pictureRect == CGRect(x: 200, y: 0, width: 400, height: 400))
        #expect(mapping.normalized(fromView: CGPoint(x: 100, y: 200)) == nil)
        #expect(mapping.normalized(fromView: CGPoint(x: 700, y: 200)) == nil)
        #expect(mapping.viewPoint(x: 0, y: 65535) == CGPoint(x: 200, y: 400))
        let clamped = try #require(mapping.normalizedClamped(fromView: CGPoint(x: 100, y: 500)))
        #expect(clamped == (0, 65535))
    }

    @Test func invalidUntilBothSizesAreKnown() {
        let mapping = ViewportMapping(videoSize: .zero, viewSize: CGSize(width: 100, height: 100))
        #expect(!mapping.isValid)
        #expect(mapping.pictureRect == .zero)
        #expect(mapping.normalized(fromView: CGPoint(x: 1, y: 1)) == nil)
        #expect(mapping.normalizedClamped(fromView: CGPoint(x: 1, y: 1)) == nil)
    }

    @Test func zoomAndCenterRoundTrip() throws {
        var mapping = ViewportMapping(videoSize: CGSize(width: 1920, height: 1200), viewSize: CGSize(width: 400, height: 800))
        mapping.zoom = 3
        mapping.center = CGPoint(x: 0.25, y: 0.75)
        // The chosen centre is in the middle of the view.
        let centre = try #require(mapping.normalized(fromView: CGPoint(x: 200, y: 400)))
        #expect(abs(Int(centre.x) - 16384) <= 1 && abs(Int(centre.y) - 49151) <= 1)
        #expect(mapping.pictureRect.width == 1200)
        for point in [CGPoint(x: 10, y: 300), CGPoint(x: 390, y: 420), CGPoint(x: 123.5, y: 456.25)] {
            let wire = try #require(mapping.normalized(fromView: point))
            let back = mapping.viewPoint(x: wire.x, y: wire.y)
            #expect(abs(back.x - point.x) < 0.02 && abs(back.y - point.y) < 0.02)
        }
        #expect(abs(mapping.videoUnitsPerViewPoint - 1.6) < 0.0001)
    }
}
