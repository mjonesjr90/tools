import CoreGraphics
import Testing
@testable import RDInput

/// The deck sizes are the ones measured on the iPhone Duo simulator (docs/M5-DESIGN.md §3.1).
@Suite struct DeckLayoutTests {
    static let laptop = CGSize(width: 669, height: 421.5)
    static let book = CGSize(width: 371.5, height: 553)

    private static func rects(_ layout: DeckLayout) -> [CGRect] {
        switch layout {
        case .hidden: []
        case .overlay(let keyboard): [keyboard]
        case .full(let keyboard, let trackpad): [keyboard, trackpad]
        case .compact(let trackpad, let keyRow, _): [trackpad, keyRow]
        }
    }

    @Test func layeredIsHiddenUntilTheKeyboardIsToggled() {
        let size = CGSize(width: 466, height: 678)
        #expect(DeckLayout.resolve(size: size, isLayered: true, keyboardToggled: false) == .hidden)
        #expect(
            DeckLayout.resolve(size: size, isLayered: true, keyboardToggled: true)
                == .overlay(keyboard: CGRect(x: 0, y: 418, width: 466, height: 260)))
        #expect(!DeckLayout.isLaptop(size: size, isLayered: true))
    }

    @Test func aShortLayeredDeckGivesTheKeyboardAtMostItsShare() {
        guard case .overlay(let keyboard) = DeckLayout.resolve(
            size: CGSize(width: 678, height: 400), isLayered: true, keyboardToggled: true)
        else {
            Issue.record("not an overlay")
            return
        }
        #expect(abs(keyboard.height - 220) < 0.001 && abs(keyboard.maxY - 400) < 0.001)
    }

    @Test func theLaptopDeckHasKeyboardAndTrackpad() {
        guard case .full(let keyboard, let trackpad) = DeckLayout.resolve(size: Self.laptop, isLayered: false, keyboardToggled: false)
        else {
            Issue.record("not the full deck")
            return
        }
        // 15 key units across 669 pt: 44.6 pt keys, 5.7 rows at 0.9.
        #expect(keyboard.minY == 0 && keyboard.width == 669 && abs(keyboard.height - 228.8) < 0.1)
        #expect(abs(trackpad.minY - 236.8) < 0.1 && abs(trackpad.height - 184.7) < 0.1 && trackpad.width == 669)
        #expect(abs(trackpad.maxY - 421.5) < 0.001)
        #expect(DeckLayout.isLaptop(size: Self.laptop, isLayered: false))
    }

    @Test func togglingTheLaptopDeckGivesABareTrackpad() {
        let layout = DeckLayout.resolve(size: Self.laptop, isLayered: false, keyboardToggled: true)
        #expect(
            layout == .compact(
                trackpad: CGRect(x: 0, y: 0, width: 669, height: 365.5),
                keyRow: CGRect(x: 0, y: 373.5, width: 669, height: 48), keyboard: nil))
    }

    @Test func theBookDeckIsATrackpadOverAKeyRow() {
        let trackpad = CGRect(x: 0, y: 0, width: 371.5, height: 497)
        let keyRow = CGRect(x: 0, y: 505, width: 371.5, height: 48)
        #expect(
            DeckLayout.resolve(size: Self.book, isLayered: false, keyboardToggled: false)
                == .compact(trackpad: trackpad, keyRow: keyRow, keyboard: nil))
        // Toggled, the keyboard covers the trackpad.
        #expect(
            DeckLayout.resolve(size: Self.book, isLayered: false, keyboardToggled: true)
                == .compact(trackpad: trackpad, keyRow: keyRow, keyboard: trackpad))
        #expect(!DeckLayout.isLaptop(size: Self.book, isLayered: false))
    }

    @Test func theKeyWidthBoundary() {
        // 34 pt keys need 510 pt.
        #expect(DeckLayout.isLaptop(size: CGSize(width: 510, height: 400), isLayered: false))
        #expect(!DeckLayout.isLaptop(size: CGSize(width: 509, height: 400), isLayered: false))
    }

    @Test func aDeckTooShortForBothIsCompact() {
        // 669 wide needs 228.8 + 8 + 120.
        #expect(!DeckLayout.isLaptop(size: CGSize(width: 669, height: 356), isLayered: false))
        #expect(DeckLayout.isLaptop(size: CGSize(width: 669, height: 357), isLayered: false))
        guard case .compact = DeckLayout.resolve(size: CGSize(width: 669, height: 300), isLayered: false, keyboardToggled: false)
        else {
            Issue.record("not compact")
            return
        }
    }

    @Test func rectanglesStayInsideTheDeckAndApart() {
        let sizes = [Self.laptop, Self.book, CGSize(width: 466, height: 678), CGSize(width: 300, height: 30), .zero]
        for size in sizes {
            for layered in [true, false] {
                for toggled in [true, false] {
                    let layout = DeckLayout.resolve(size: size, isLayered: layered, keyboardToggled: toggled)
                    let rects = Self.rects(layout)
                    let deck = CGRect(origin: .zero, size: size).insetBy(dx: -0.001, dy: -0.001)
                    for rect in rects {
                        #expect(rect.width >= 0 && rect.height >= 0 && (rect.isEmpty || deck.contains(rect)), "\(layout)")
                    }
                    if rects.count == 2 {
                        let overlap = rects[0].intersection(rects[1])
                        #expect(overlap.isNull || overlap.height < 0.001 || overlap.width < 0.001 || size.height < 60, "\(layout)")
                    }
                }
            }
        }
    }

    @Test func metricsAreData() {
        var metrics = DeckLayout.Metrics()
        metrics.minKeyWidth = 20
        #expect(DeckLayout.isLaptop(size: Self.book, isLayered: false, metrics: metrics))
    }
}
