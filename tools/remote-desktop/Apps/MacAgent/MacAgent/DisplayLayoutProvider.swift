import CoreGraphics
import RDInput
import Synchronization

/// The Mac's display arrangement as the input injector needs it: every active display's bounds in
/// global points (origin at the top-left of the main display, y down), which is the space `CGEvent`
/// positions use (M2-DESIGN §3.3). Read once and again whenever the arrangement changes, so asking
/// for it on every input event costs a lock and nothing else.
final class DisplayLayoutProvider: Sendable {
    static let shared = DisplayLayoutProvider()

    private let cached = Mutex(DisplayLayout())

    init() {
        reload()
        CGDisplayRegisterReconfigurationCallback(Self.reconfigured, Unmanaged.passUnretained(self).toOpaque())
    }

    deinit {
        CGDisplayRemoveReconfigurationCallback(Self.reconfigured, Unmanaged.passUnretained(self).toOpaque())
    }

    /// The arrangement as of the last reconfiguration.
    var layout: DisplayLayout { cached.withLock { $0 } }

    func reload() {
        let layout = Self.current()
        cached.withLock { $0 = layout }
    }

    /// Reads the arrangement from CoreGraphics now.
    static func current() -> DisplayLayout {
        var count: UInt32 = 0
        guard CGGetActiveDisplayList(0, nil, &count) == .success, count > 0 else { return DisplayLayout() }
        var ids = [CGDirectDisplayID](repeating: 0, count: Int(count))
        guard CGGetActiveDisplayList(count, &ids, &count) == .success else { return DisplayLayout() }
        return DisplayLayout(displays: ids.prefix(Int(count)).map { DisplayInfo(id: $0, bounds: CGDisplayBounds($0)) })
    }

    /// Called before and after every change; only the "after" call has the new bounds.
    private static let reconfigured: CGDisplayReconfigurationCallBack = { _, flags, userInfo in
        guard let userInfo, !flags.contains(.beginConfigurationFlag) else { return }
        Unmanaged<DisplayLayoutProvider>.fromOpaque(userInfo).takeUnretainedValue().reload()
    }
}
