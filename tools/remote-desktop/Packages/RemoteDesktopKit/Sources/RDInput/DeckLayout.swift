import CoreGraphics

/// What the input deck shows in the space it has (docs/M5-DESIGN.md §3.1). Rectangles are in the
/// deck's points, inside its safe area.
public enum DeckLayout: Sendable, Equatable {
    /// Layered over the screen with the keyboard off: draws nothing and takes no touches.
    case hidden
    /// Layered over the screen: the keyboard along the bottom edge.
    case overlay(keyboard: CGRect)
    /// Beside the screen with room for both: the laptop deck, keyboard above the trackpad.
    case full(keyboard: CGRect, trackpad: CGRect)
    /// Beside the screen: a trackpad over a row of keys. With `keyboard`, the full keyboard
    /// covers the trackpad.
    case compact(trackpad: CGRect, keyRow: CGRect, keyboard: CGRect?)

    public struct Metrics: Sendable, Equatable {
        /// A deck whose keys would be narrower than this shows the trackpad and the key row instead.
        public var minKeyWidth: CGFloat = 34
        /// A letter row's height over a key's width.
        public var rowHeightPerKeyWidth: CGFloat = 0.9
        public var minTrackpadHeight: CGFloat = 120
        public var keyRowHeight: CGFloat = 48
        /// Between the keyboard (or the key row) and the trackpad.
        public var spacing: CGFloat = 8
        /// The layered keyboard's height, when the deck is tall enough.
        public var overlayHeight: CGFloat = 260
        /// The most of a layered deck the keyboard may cover.
        public var overlayMaxShare: CGFloat = 0.55
        /// The laptop pose's control row, which the screen pane draws above the picture.
        public var controlRowHeight: CGFloat = 36

        public init() {}
    }

    /// The deck and the keyboard's laptop size for a deck that fits both, else `nil`.
    private static func laptopKeyboardHeight(size: CGSize, layout: KeyboardLayout, metrics: Metrics) -> CGFloat? {
        guard layout.width > 0, size.width > 0, size.height > 0 else { return nil }
        let unit = size.width / layout.width
        guard unit >= metrics.minKeyWidth else { return nil }
        let height = unit * metrics.rowHeightPerKeyWidth * layout.height()
        return size.height - height - metrics.spacing >= metrics.minTrackpadHeight ? height : nil
    }

    /// True for a deck beside the screen that has room for the keyboard and the trackpad: the
    /// laptop pose, whether or not the keyboard is toggled away. The screen pane then hides the
    /// system bars and draws its own control row.
    public static func isLaptop(
        size: CGSize, isLayered: Bool, layout: KeyboardLayout = .macANSI, metrics: Metrics = .init()
    ) -> Bool {
        !isLayered && laptopKeyboardHeight(size: size, layout: layout, metrics: metrics) != nil
    }

    /// - Parameters:
    ///   - size: The deck's size inside its safe area.
    ///   - isLayered: The deck lies over the screen (`overlayArrangementZIndex > 0`), not beside it.
    ///   - keyboardToggled: The Keyboard button's state. Layered: show the keyboard. Beside the
    ///     screen: the opposite of what the size gives by itself.
    public static func resolve(
        size: CGSize, isLayered: Bool, keyboardToggled: Bool, layout: KeyboardLayout = .macANSI,
        metrics: Metrics = .init()
    ) -> DeckLayout {
        let width = max(size.width, 0)
        let height = max(size.height, 0)
        if isLayered {
            guard keyboardToggled, width > 0, height > 0 else { return .hidden }
            let keyboard = min(metrics.overlayHeight, height * metrics.overlayMaxShare)
            return .overlay(keyboard: CGRect(x: 0, y: height - keyboard, width: width, height: keyboard))
        }
        if !keyboardToggled, let keyboard = laptopKeyboardHeight(size: size, layout: layout, metrics: metrics) {
            let top = keyboard + metrics.spacing
            return .full(
                keyboard: CGRect(x: 0, y: 0, width: width, height: keyboard),
                trackpad: CGRect(x: 0, y: top, width: width, height: height - top))
        }
        let keyRow = min(metrics.keyRowHeight, height)
        let trackpad = CGRect(x: 0, y: 0, width: width, height: max(height - keyRow - metrics.spacing, 0))
        let fitsBoth = laptopKeyboardHeight(size: size, layout: layout, metrics: metrics) != nil
        return .compact(
            trackpad: trackpad, keyRow: CGRect(x: 0, y: height - keyRow, width: width, height: keyRow),
            // A deck that fits both was toggled to a bare trackpad; a narrow one to its keyboard.
            keyboard: keyboardToggled && !fitsBoth ? trackpad : nil)
    }
}
