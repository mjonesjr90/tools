import Foundation
import RDProtocol

/// `-rd.rateLog YES`: appends each `AgentStats` (about once a second while streaming) to
/// `~/Library/Application Support/RemoteDesktopAgent/rate.csv`, for tuning the rate controller
/// (M4-DESIGN §13 R2). Off by default.
final class RateLog: Sendable {
    static var isRequested: Bool { UserDefaults.standard.bool(forKey: "rd.rateLog") }

    let url = URL.applicationSupportDirectory.appending(path: "RemoteDesktopAgent/rate.csv")
    private let queue = DispatchQueue(label: "rd.rateLog", qos: .utility)

    private static let header = "date,targetBitrate,sentBitrate,encodedFps,targetFps,framesSkipped,"
        + "framesDroppedByEncoder,sendDelayMs,scale,path,relayRegion,state,transportRttMs,reason\n"

    func write(_ stats: AgentStats) {
        let fields: [String] = [
            Date.now.formatted(.iso8601), "\(stats.targetBitrate)", "\(stats.sentBitrate)",
            String(format: "%.1f", stats.encodedFps), "\(stats.targetFps)", "\(stats.framesSkipped)",
            "\(stats.framesDroppedByEncoder)", String(format: "%.1f", stats.sendDelayMs), "\(stats.scale)",
            stats.path.rawValue, stats.relayRegion ?? "", stats.state,
            stats.transportRttMs.map { String(format: "%.0f", $0) } ?? "",
            "\"\((stats.reason ?? "").replacingOccurrences(of: "\"", with: "'"))\"",
        ]
        let line = fields.joined(separator: ",") + "\n"
        let url = url
        queue.async {
            if let handle = try? FileHandle(forWritingTo: url) {
                handle.seekToEndOfFile()
                handle.write(Data(line.utf8))
                try? handle.close()
            } else {
                try? Data((Self.header + line).utf8).write(to: url)
            }
        }
    }
}
