import AppKit
import ApplicationServices

/// Accessibility (TCC) state for the agent: needed to post mouse and keyboard events (M2-DESIGN §3.6).
/// Unlike Screen Recording, a new grant applies to the running process, so the agent polls instead of relaunching.
@MainActor
enum AccessibilityPermission {
    static var isGranted: Bool { AXIsProcessTrusted() }

    /// Shows the system alert that offers to open System Settings (and adds the agent to the list, switched off).
    /// `kAXTrustedCheckOptionPrompt` is not concurrency-safe in Swift 6, hence its string value.
    static func request() {
        let options = ["AXTrustedCheckOptionPrompt": true] as CFDictionary
        if !AXIsProcessTrustedWithOptions(options) {
            openSettings()
        }
    }

    static func openSettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") {
            NSWorkspace.shared.open(url)
        }
    }

    /// Fallback when System Settings does not list the agent: reveal it so it can be added with + or dragged in.
    static func revealApp() {
        NSWorkspace.shared.activateFileViewerSelecting([Bundle.main.bundleURL])
    }
}
