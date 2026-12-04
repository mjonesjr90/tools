import Foundation
import RDProtocol
import VideoToolbox

/// The viewer's settings that shape a session (M4-DESIGN §9.2, §11 Q3 and Q4). Stored in `UserDefaults`;
/// the hosts screen edits them with `@AppStorage` under the same keys.
enum SessionSettings {
    static let lowFrameRateKey = "rd.fps30"
    static let h264OnlyKey = "rd.h264Only"
    static let statsDisplayKey = "rd.statsDisplay"
    static let cellularLimitKey = "rd.cellularLimit"

    /// The video bitrate ceiling on cellular (Q3): 8 Mbit/s by default, about 3.6 GB an hour at worst.
    enum CellularLimit: Int, CaseIterable, Identifiable {
        case mbit3 = 3, mbit8 = 8, mbit15 = 15
        /// No ceiling from this side. The agent caps cellular at 8 Mbit/s when the viewer sends none, so this
        /// sends a ceiling the stream never reaches.
        case unlimited = 0
        var id: Self { self }

        var bitrate: Int { self == .unlimited ? 100_000_000 : rawValue * 1_000_000 }

        var title: String { self == .unlimited ? "No Limit" : "\(rawValue) Mbit/s" }
    }

    static var cellularLimit: CellularLimit {
        CellularLimit(rawValue: UserDefaults.standard.object(forKey: cellularLimitKey) as? Int ?? 8) ?? .mbit8
    }

    /// The ceiling in Low Data Mode, on any network (Q3).
    static let lowDataModeBitrate = 1_500_000

    /// How much the stats overlay shows.
    enum StatsDisplay: String, CaseIterable, Identifiable {
        case off, compact, detailed
        var id: Self { self }

        var title: String {
            switch self {
            case .off: "Off"
            case .compact: "Compact"
            case .detailed: "Detailed"
            }
        }
    }

    /// "H.264 only" (Q4): HEVC is the default whenever both sides can.
    static var h264Only: Bool { UserDefaults.standard.bool(forKey: h264OnlyKey) }

    static var statsDisplay: StatsDisplay {
        get { StatsDisplay(rawValue: UserDefaults.standard.string(forKey: statsDisplayKey) ?? "") ?? .compact }
        set { UserDefaults.standard.set(newValue.rawValue, forKey: statsDisplayKey) }
    }

    /// Whether this device decodes HEVC in hardware. The Simulator usually says no, so it streams H.264.
    static let canDecodeHEVC = VTIsHardwareDecodeSupported(kCMVideoCodecType_HEVC)

    // MARK: Clipboard (M7-DESIGN §4.4)

    static let clipboardFromMacKey = "rd.clipboardFromMac"
    static let clipboardAutoSendKey = "rd.clipboardAutoSend"
    static let clipboardCellularImagesKey = "rd.clipboardCellularImages"
    /// Set once the note about iOS's *Allow Paste* question has been shown.
    static let clipboardAutoSendNoteShownKey = "rd.clipboardAutoSendNoteShown"

    /// The Mac's copies arrive by themselves (`ClipboardPolicy.push`). On by default.
    static var clipboardFromMac: Bool { UserDefaults.standard.object(forKey: clipboardFromMacKey) as? Bool ?? true }

    static let clipboardPasteOnMacKey = "rd.clipboardPasteOnMac"

    /// The Paste button also presses ⌘V on the Mac, so the text lands at the Mac's cursor (owner, device test). On by
    /// default; off, Paste only fills the Mac's clipboard.
    static var clipboardPasteOnMac: Bool { UserDefaults.standard.object(forKey: clipboardPasteOnMacKey) as? Bool ?? true }

    /// Send this device's clipboard when the app comes back, if it changed (Q1: off by default).
    static var clipboardAutoSend: Bool { UserDefaults.standard.bool(forKey: clipboardAutoSendKey) }

    /// The largest image on cellular, either way (Q4): 1 MB by default.
    enum CellularClipboardImages: Int, CaseIterable, Identifiable {
        case none = 0, mib1 = 1, mib8 = 8
        var id: Self { self }

        var bytes: Int { rawValue << 20 }

        var title: String {
            switch self {
            case .none: "No Images"
            case .mib1: "1 MB"
            case .mib8: "8 MB"
            }
        }
    }

    static var clipboardCellularImages: CellularClipboardImages {
        CellularClipboardImages(rawValue: UserDefaults.standard.object(forKey: clipboardCellularImagesKey) as? Int ?? 1)
            ?? .mib1
    }

    /// What may travel either way on this network (Q4): text only in Low Data Mode, the setting's image cap on
    /// cellular, up to 8 MB otherwise.
    static func clipboardLimits(for network: NetworkKind.Status) -> ClipboardLimits {
        if network.constrained { return .textOnly }
        var limits = ClipboardLimits()
        if network.kind == NetworkKind.cellular { limits.maxImageBytes = clipboardCellularImages.bytes }
        return limits
    }

    /// The codecs to list in `Hello`, most preferred first.
    static var videoCodecs: [String] {
        h264Only || !canDecodeHEVC ? ["h264"] : ["hevc", "h264"]
    }
}
