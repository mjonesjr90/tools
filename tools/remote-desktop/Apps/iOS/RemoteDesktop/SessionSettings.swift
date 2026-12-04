import Foundation
import VideoToolbox

/// The viewer's settings that shape a session (M4-DESIGN §9.2, §11 Q3 and Q4). Stored in `UserDefaults`;
/// the hosts screen edits them with `@AppStorage` under the same keys.
enum SessionSettings {
    static let lowFrameRateKey = "rd.fps30"
    static let h264OnlyKey = "rd.h264Only"
    static let statsDisplayKey = "rd.statsDisplay"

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

    /// The codecs to list in `Hello`, most preferred first.
    static var videoCodecs: [String] {
        h264Only || !canDecodeHEVC ? ["h264"] : ["hevc", "h264"]
    }
}
