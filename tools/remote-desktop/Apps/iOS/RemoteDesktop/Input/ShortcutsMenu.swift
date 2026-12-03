import RDInput
import RDProtocol
import SwiftUI

/// Chords iOS keeps for itself (Cmd-Tab, Cmd-Space…) never reach the app from a hardware keyboard, so the
/// toolbar sends them (M2-DESIGN §4.3).
struct ShortcutsMenu: View {
    let onInput: (InputEvent) -> Void

    private struct Shortcut: Identifiable {
        let title: String
        let symbol: String
        let modifiers: [KeyCode]
        let key: KeyCode
        var id: String { title }
    }

    private static let shortcuts: [Shortcut] = [
        Shortcut(title: "App Switcher (⌘⇥)", symbol: "square.stack", modifiers: [.command], key: .tab),
        Shortcut(title: "Spotlight (⌘Space)", symbol: "magnifyingglass", modifiers: [.command], key: .space),
        Shortcut(title: "Mission Control (⌃↑)", symbol: "rectangle.3.group", modifiers: [.control], key: .upArrow),
        Shortcut(title: "Show Desktop (F11)", symbol: "menubar.dock.rectangle", modifiers: [], key: .f11),
        Shortcut(title: "Hide App (⌘H)", symbol: "eye.slash", modifiers: [.command], key: .ansiH),
        Shortcut(title: "Close Window (⌘W)", symbol: "xmark.rectangle", modifiers: [.command], key: .ansiW),
        Shortcut(title: "Quit App (⌘Q)", symbol: "xmark.app", modifiers: [.command], key: .ansiQ),
        Shortcut(title: "Lock Screen (⌃⌘Q)", symbol: "lock", modifiers: [.control, .command], key: .ansiQ),
    ]

    var body: some View {
        Menu("Shortcuts", systemImage: "command") {
            ForEach(Self.shortcuts) { shortcut in
                Button(shortcut.title, systemImage: shortcut.symbol) {
                    for event in KeyChord.events(modifiers: shortcut.modifiers, key: shortcut.key) {
                        onInput(event)
                    }
                }
            }
        }
    }
}
