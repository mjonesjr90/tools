import AppKit
import RDSession
import Synchronization

/// The Mac's current pointer image, for a viewer that draws the pointer itself (M4-DESIGN §5, owner decision
/// Q2). ScreenCaptureKit has no shape API, so this reads `+[NSCursor currentSystemCursor]`, which is
/// deprecated but works on macOS 27.2. If it returns nothing, the viewer draws its arrow (§13 R5).
///
/// The session asks at up to 30 Hz from its own tasks and must not block, while AppKit wants the main
/// thread. So a main-thread timer samples the cursor into `latest`, and runs only while the session keeps
/// asking: it stops after 2 s without a request and restarts on the next one (that request gets the
/// previous value).
final class SystemCursorShapeSource: CursorShapeSource {
    private struct State {
        var latest: CursorImage?
        var lastRequest = ContinuousClock.now
        var sampling = false
        /// PNGs by a cheap key of the image, so the same cursor yields the same bytes without re-encoding.
        var cache: [Int: CursorImage] = [:]
    }

    private let state = Mutex(State())

    func currentCursor() -> CursorImage? {
        let (latest, start) = state.withLock { state -> (CursorImage?, Bool) in
            state.lastRequest = .now
            let start = !state.sampling
            state.sampling = true
            return (state.latest, start)
        }
        if start {
            DispatchQueue.main.async { self.startSampling() }
        }
        return latest
    }

    @MainActor
    private func startSampling() {
        sample()
        Timer.scheduledTimer(withTimeInterval: 1.0 / 30, repeats: true) { [weak self] timer in
            let keepGoing = MainActor.assumeIsolated { self?.tick() ?? false }
            if !keepGoing { timer.invalidate() }
        }
    }

    /// One timer tick: samples, or stops once nobody has asked for 2 s. Returns whether to keep going.
    @MainActor
    private func tick() -> Bool {
        let idle = state.withLock { state in
            guard ContinuousClock.now - state.lastRequest > .seconds(2) else { return false }
            state.sampling = false
            return true
        }
        if !idle { sample() }
        return !idle
    }

    @MainActor
    private func sample() {
        let image = Self.systemCursor().flatMap(cursorImage)
        state.withLock { $0.latest = image }
    }

    @MainActor
    private func cursorImage(_ cursor: NSCursor) -> CursorImage? {
        let image = cursor.image
        guard let rep = image.representations.max(by: { $0.pixelsWide < $1.pixelsWide }),
              rep.pixelsWide > 0, image.size.width > 0 else { return nil }
        let scale = max(1, min(2, Int((Double(rep.pixelsWide) / image.size.width).rounded())))
        let hot = cursor.hotSpot
        var hasher = Hasher()
        hasher.combine(ObjectIdentifier(image))
        hasher.combine(rep.pixelsWide)
        hasher.combine(rep.pixelsHigh)
        hasher.combine(hot.x)
        hasher.combine(hot.y)
        let key = hasher.finalize()
        if let cached = state.withLock({ $0.cache[key] }) { return cached }

        let width = Int(image.size.width) * scale, height = Int(image.size.height) * scale
        guard let bitmap = NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: width, pixelsHigh: height, bitsPerSample: 8, samplesPerPixel: 4,
            hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)
        else { return nil }
        bitmap.size = image.size
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: bitmap)
        image.draw(in: NSRect(origin: .zero, size: image.size))
        NSGraphicsContext.restoreGraphicsState()
        guard let png = bitmap.representation(using: .png, properties: [:]) else { return nil }
        let result = CursorImage(png: png, width: width, height: height,
                                 hotX: Int(hot.x) * scale, hotY: Int(hot.y) * scale, pixelsPerPoint: scale)
        state.withLock { state in
            if state.cache.count > 64 { state.cache.removeAll() }
            state.cache[key] = result
        }
        return result
    }

    /// `+[NSCursor currentSystemCursor]` by selector: the Swift name is deprecated, and the app builds
    /// without warnings.
    @MainActor
    private static func systemCursor() -> NSCursor? {
        let selector = NSSelectorFromString("currentSystemCursor")
        guard NSCursor.responds(to: selector) else { return nil }
        return NSCursor.perform(selector)?.takeUnretainedValue() as? NSCursor
    }
}
