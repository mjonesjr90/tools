import Network

/// What kind of network the device is on (M4-DESIGN §8): read from the system path, because the session's
/// own connection runs inside the Tailscale tunnel and always looks like "other".
enum NetworkKind {
    static let wifi = "wifi", cellular = "cellular", wired = "wired", other = "other"

    struct Status: Equatable, Sendable {
        /// `ClientStats.network`: "wifi", "cellular", "wired", "other", or `nil` with no network.
        var kind: String?
        /// Low Data Mode.
        var constrained = false
    }

    static func status(of path: NWPath) -> Status {
        guard path.status == .satisfied else { return Status(kind: nil, constrained: path.isConstrained) }
        return Status(kind: kind(of: path), constrained: path.isConstrained)
    }

    /// The physical interface: the one the path uses, or under a VPN that takes the whole path (the
    /// tunnel is "other") the first physical interface available, which is the one the system prefers.
    private static func kind(of path: NWPath) -> String {
        for (type, name) in [(NWInterface.InterfaceType.wifi, wifi), (.cellular, cellular), (.wiredEthernet, wired)]
        where path.usesInterfaceType(type) {
            return name
        }
        for interface in path.availableInterfaces {
            switch interface.type {
            case .wifi: return wifi
            case .cellular: return cellular
            case .wiredEthernet: return wired
            default: continue
            }
        }
        return other
    }

    /// The status now and on every change, from a monitor that lives as long as the iteration.
    static func updates() -> AsyncStream<Status> {
        AsyncStream { continuation in
            let monitor = NWPathMonitor()
            monitor.pathUpdateHandler = { path in continuation.yield(status(of: path)) }
            continuation.onTermination = { _ in monitor.cancel() }
            monitor.start(queue: DispatchQueue(label: "rd.network"))
        }
    }
}
