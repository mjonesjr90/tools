import Foundation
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

    /// The codecs to list in `Hello`, most preferred first.
    static var videoCodecs: [String] {
        h264Only || !canDecodeHEVC ? ["h264"] : ["hevc", "h264"]
    }
}
