import Foundation

/// One input event from the viewer, as it travels on the input stream (docs/M2-DESIGN.md §2.2).
///
/// Acceleration, click counts, momentum, key repeat and modifier latching are all computed on the
/// client; the agent only injects what it is told.
public enum InputEvent: Sendable, Equatable {
    /// Move the pointer by a delta in Mac points (+x right, +y down), already accelerated.
    case moveRelative(dx: Float, dy: Float)
    /// Move the pointer to a position normalized over the streamed display: `0` is the left/top
    /// edge, `65535` the right/bottom. `epoch` is the `VideoConfig.epoch` the client was showing.
    case moveAbsolute(epoch: UInt8, x: UInt16, y: UInt16)
    /// Press or release a button at the current pointer position.
    case button(MouseButton, down: Bool, clickCount: UInt8)
    /// Scroll. Deltas are as `CGEvent` wants them: positive `dy` scrolls up, positive `dx` left.
    case scroll(dx: Float, dy: Float, phase: ScrollPhase, momentum: MomentumPhase, lineUnits: Bool)
    /// A key transition. Modifier keys are sent the same way; there is no modifier mask.
    case key(KeyCode, KeyAction)
    /// Text with no key (emoji, dictation). At most `InputCodec.maxTextBytes` of UTF-8.
    case text(String)
    /// Release every held key and button now.
    case releaseAll
}

/// A mouse button number: 0 left, 1 right, 2 middle, 3 and up are "other" buttons.
public struct MouseButton: RawRepresentable, Sendable, Hashable {
    public var rawValue: UInt8
    public init(rawValue: UInt8) { self.rawValue = rawValue }

    public static let left = MouseButton(rawValue: 0)
    public static let right = MouseButton(rawValue: 1)
    public static let middle = MouseButton(rawValue: 2)
}

/// Raw values match `CGScrollPhase`.
public enum ScrollPhase: UInt8, Sendable, CaseIterable {
    case none = 0
    case began = 1
    case changed = 2
    case ended = 4
    case cancelled = 8
    case mayBegin = 128
}

/// Raw values match `CGMomentumScrollPhase`.
public enum MomentumPhase: UInt8, Sendable, CaseIterable {
    case none = 0
    case begin = 1
    case `continue` = 2
    case end = 3
}

public enum KeyAction: UInt8, Sendable, CaseIterable {
    case up = 0
    case down = 1
    case `repeat` = 2
}

/// Agent → client: where the Mac's pointer is, and how much of the client's input has been applied.
public struct CursorReport: Sendable, Equatable {
    /// The `seq` of the last client event the agent applied (0 before the first).
    public var ackSeq: UInt32
    public var displayID: UInt32
    /// Position normalized over display `displayID`, like `InputEvent.moveAbsolute`.
    public var x: UInt16
    public var y: UInt16
    public var visible: Bool
    /// `displayID` is the display being streamed.
    public var onStreamedDisplay: Bool
    /// M4. Which `CursorShape` the pointer has. `0`: unknown, draw the arrow. Only meaningful
    /// once the shape with that ID has been sent; always `0` from an older agent.
    public var shapeID: UInt16

    public init(
        ackSeq: UInt32, displayID: UInt32, x: UInt16, y: UInt16, visible: Bool = true, onStreamedDisplay: Bool = true,
        shapeID: UInt16 = 0
    ) {
        self.shapeID = shapeID
        self.ackSeq = ackSeq
        self.displayID = displayID
        self.x = x
        self.y = y
        self.visible = visible
        self.onStreamedDisplay = onStreamedDisplay
    }
}

/// Agent → client (M4): one pointer image. Sent once per shape per session, before the first
/// `CursorReport` that names its `id`.
public struct CursorShape: Sendable, Equatable {
    /// Assigned by the agent, per session, never 0. An ID can be reused for another image; the
    /// agent then sends the shape again.
    public var id: UInt16
    /// The image's size and hot spot, in image pixels.
    public var width: Int
    public var height: Int
    public var hotX: Int
    public var hotY: Int
    /// Image pixels per Mac point: 1 or 2.
    public var pixelsPerPoint: Int
    public var png: Data

    public init(id: UInt16, width: Int, height: Int, hotX: Int, hotY: Int, pixelsPerPoint: Int, png: Data) {
        self.id = id
        self.width = width
        self.height = height
        self.hotX = hotX
        self.hotY = hotY
        self.pixelsPerPoint = pixelsPerPoint
        self.png = png
    }
}
