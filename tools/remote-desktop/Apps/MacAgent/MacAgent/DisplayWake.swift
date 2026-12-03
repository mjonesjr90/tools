import CoreGraphics
import Foundation
import IOKit.pwr_mgt
import Synchronization

/// Wakes the Mac's display for a viewer and keeps it from idling to sleep while one is connected.
///
/// ScreenCaptureKit lists no display while it is asleep (lid closed with an external display that went idle,
/// or display sleep after the energy settings' timeout), so without this a remote session gets
/// "display not found". System sleep is not prevented here: an asleep Mac isn't reachable anyway (M11).
final class DisplayWake: Sendable {
    private let assertion = Mutex<IOPMAssertionID?>(nil)

    /// Declares user activity, which turns a sleeping display on, as a key press would.
    static func wake() {
        var id = IOPMAssertionID(0)
        IOPMAssertionDeclareUserActivity("Remote Desktop viewer connected" as CFString, kIOPMUserActiveLocal, &id)
    }

    /// True when the main display (the external one when the lid is closed) is on.
    static var isAwake: Bool { CGDisplayIsAsleep(CGMainDisplayID()) == 0 }

    /// Wakes the display and waits up to `timeout` for it to come on. Returns whether it is on.
    @discardableResult
    static func wakeAndWait(timeout: Duration = .seconds(3)) async -> Bool {
        if isAwake { return true }
        wake()
        let deadline = ContinuousClock.now + timeout
        while !isAwake, ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(100))
        }
        return isAwake
    }

    /// Wakes the display and holds it on until `release()`. Calling it again keeps the one assertion.
    func hold() {
        Self.wake()
        assertion.withLock { current in
            guard current == nil else { return }
            var id = IOPMAssertionID(0)
            let result = IOPMAssertionCreateWithName(
                kIOPMAssertionTypePreventUserIdleDisplaySleep as CFString,
                IOPMAssertionLevel(kIOPMAssertionLevelOn),
                "Remote Desktop viewer connected" as CFString, &id)
            if result == kIOReturnSuccess { current = id }
        }
    }

    func release() {
        assertion.withLock { current in
            if let id = current { IOPMAssertionRelease(id) }
            current = nil
        }
    }

    deinit { release() }
}
