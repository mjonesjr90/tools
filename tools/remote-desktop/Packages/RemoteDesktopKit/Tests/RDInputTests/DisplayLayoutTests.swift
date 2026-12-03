import CoreGraphics
import Testing
@testable import RDInput

@Suite struct DisplayLayoutTests {
    let main = DisplayInfo(id: 1, bounds: CGRect(x: 0, y: 0, width: 1512, height: 982))
    /// To the left of and above the main display, so its origin is negative.
    let side = DisplayInfo(id: 2, bounds: CGRect(x: -1920, y: -200, width: 1920, height: 1080))
    var layout: DisplayLayout { DisplayLayout(displays: [main, side]) }

    @Test func normalizedToGlobalOnOneDisplay() throws {
        let single = DisplayLayout(displays: [main])
        #expect(single.point(normalizedX: 0, y: 0, on: 1) == CGPoint(x: 0, y: 0))
        let middle = try #require(single.point(normalizedX: 32768, y: 32768, on: 1))
        #expect(abs(middle.x - 756) < 0.05 && abs(middle.y - 491) < 0.05)
        #expect(single.point(normalizedX: 0, y: 0, on: 9) == nil)
    }

    @Test func roundTripOnASecondaryDisplayAtANegativeOrigin() throws {
        let point = try #require(layout.point(normalizedX: 16384, y: 49152, on: 2))
        #expect(abs(point.x - (-1920 + 480)) < 0.05)
        #expect(abs(point.y - (-200 + 810)) < 0.05)
        let back = try #require(layout.normalized(point))
        #expect(back.display == 2)
        #expect(abs(Int(back.x) - 16384) <= 1 && abs(Int(back.y) - 49152) <= 1)
        #expect(layout.normalized(CGPoint(x: 5000, y: 5000)) == nil)
        #expect(layout.normalized(CGPoint(x: 10, y: 10))?.display == 1)
    }

    @Test func farEdgeStaysOnTheDisplay() throws {
        // The right edge of the side display touches the main display's left edge.
        let edge = try #require(layout.point(normalizedX: 65535, y: 65535, on: 2))
        #expect(edge == CGPoint(x: -0.5, y: 879.5))
        #expect(layout.normalized(edge)?.display == 2)
        let origin = try #require(layout.point(normalizedX: 0, y: 0, on: 2))
        #expect(layout.normalized(origin)?.display == 2)
    }

    @Test func clamping() {
        #expect(layout.clamp(CGPoint(x: 2000, y: -50), to: 1) == CGPoint(x: 1511.5, y: 0))
        #expect(layout.clamp(CGPoint(x: -10, y: 2000), to: 1) == CGPoint(x: 0, y: 981.5))
        #expect(layout.clamp(CGPoint(x: 100, y: 100), to: 1) == CGPoint(x: 100, y: 100))
        // Union: a point on any display is kept; one in a gap goes to the nearest display.
        #expect(layout.clamp(CGPoint(x: -100, y: -100), to: nil) == CGPoint(x: -100, y: -100))
        #expect(layout.clamp(CGPoint(x: 100, y: -100), to: nil) == CGPoint(x: 100, y: 0))
        #expect(layout.clamp(CGPoint(x: 100, y: 100), to: 77) == CGPoint(x: 100, y: 100))
        #expect(DisplayLayout().clamp(CGPoint(x: 3, y: 4), to: nil) == CGPoint(x: 3, y: 4))
    }
}
