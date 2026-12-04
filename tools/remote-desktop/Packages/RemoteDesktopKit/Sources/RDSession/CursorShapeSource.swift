import Foundation

/// One pointer image as the agent's platform code hands it over (docs/M4-DESIGN.md §5.2).
public struct CursorImage: Sendable, Hashable {
    /// At most `InputCodec.maxShapeBytes`; a larger image is not sent and the viewer draws its arrow.
    public var png: Data
    /// The image's size and hot spot, in image pixels.
    public var width: Int
    public var height: Int
    public var hotX: Int
    public var hotY: Int
    /// Image pixels per Mac point: 1 or 2.
    public var pixelsPerPoint: Int

    public init(png: Data, width: Int, height: Int, hotX: Int, hotY: Int, pixelsPerPoint: Int) {
        self.png = png
        self.width = width
        self.height = height
        self.hotX = hotX
        self.hotY = hotY
        self.pixelsPerPoint = pixelsPerPoint
    }
}

/// Tells the session which pointer the Mac is showing, for a viewer that draws the pointer itself.
public protocol CursorShapeSource: Sendable {
    /// The current system cursor, or `nil` if unknown. Called at up to 30 Hz from the input
    /// stream's tasks while a local-cursor stream runs, and never otherwise; must not block.
    /// Return the same value (the same PNG bytes) for the same cursor: every new value is sent.
    func currentCursor() -> CursorImage?
}
