import Foundation

/// Keeps a listener on each of the Mac's Tailscale addresses, and only there
/// (docs/M3-DESIGN.md §5.2).
///
/// It waits while there is no Tailscale address, rebinds when the address changes and stops when
/// Tailscale goes away. It **never** binds to every interface: every bind is `.address(…)`.
///
/// Stopping the supervisor stops accepting. Connections already handed out stay open; closing
/// those is the caller's job.
public actor ListenerSupervisor {
    public enum State: Sendable, Equatable {
        case stopped
        /// No Tailscale address on this Mac right now.
        case waitingForTailscale
        case listening(addresses: [String], port: UInt16)
        /// There is an address but no listener could bind to it (the port is in use, say). Retried.
        case failed(String)
    }

    /// Every change of `state`, starting with the current one. **Single consumer.**
    public nonisolated let states: AsyncStream<State>
    /// Connections from whichever listeners are up. **Single consumer.**
    public nonisolated let connections: AsyncStream<any TransportConnection>
    /// The peer address of each connection that failed its handshake, from all listeners. **Single consumer.**
    public nonisolated let refusedHandshakes: AsyncStream<String?>

    public private(set) var state: State = .stopped

    private struct Bound {
        var id: UInt64
        var listener: any TransportListener
        var pumps: [Task<Void, Never>]
    }

    private let transport: any Transport
    private let port: UInt16
    private let addresses: @Sendable () -> [String]
    private let pollInterval: Duration
    private let stateContinuation: AsyncStream<State>.Continuation
    private let connectionContinuation: AsyncStream<any TransportConnection>.Continuation
    private let refusalContinuation: AsyncStream<String?>.Continuation

    private var wanted = false
    private var bound: [String: Bound] = [:]
    private var pollTask: Task<Void, Never>?
    private var lastPass: Task<Void, Never>?
    private var nextBindingID: UInt64 = 0

    /// - Parameters:
    ///   - addresses: The addresses to listen on right now, most important first; normally
    ///     `{ LocalInterfaces.tailscale().map(\.address) }`. Asked on every poll and `refresh()`.
    ///   - pollInterval: How often to look for a change when nobody calls `refresh()`.
    public init(
        transport: any Transport, port: UInt16 = Endpoint.defaultPort, addresses: @escaping @Sendable () -> [String],
        pollInterval: Duration = .seconds(5)
    ) {
        self.transport = transport
        self.port = port
        self.addresses = addresses
        self.pollInterval = pollInterval
        (states, stateContinuation) = AsyncStream.makeStream(bufferingPolicy: .bufferingNewest(16))
        (connections, connectionContinuation) = AsyncStream.makeStream()
        (refusedHandshakes, refusalContinuation) = AsyncStream.makeStream(bufferingPolicy: .bufferingNewest(64))
        stateContinuation.yield(.stopped)
    }

    deinit {
        pollTask?.cancel()
        for entry in bound.values {
            for pump in entry.pumps { pump.cancel() }
        }
        stateContinuation.finish()
        connectionContinuation.finish()
        refusalContinuation.finish()
    }

    /// Starts listening as soon as there is an address. Returns at once; watch `states`.
    public func start() {
        guard !wanted else { return }
        wanted = true
        let interval = pollInterval
        pollTask = Task { [weak self] in
            while !Task.isCancelled {
                await self?.refresh()
                do { try await Task.sleep(for: interval) } catch { return }
            }
        }
    }

    /// Stops every listener. `start()` can be called again later.
    public func stop() async {
        wanted = false
        pollTask?.cancel()
        pollTask = nil
        await reconcile()
    }

    /// Looks at the addresses now. The app calls this from an `NWPathMonitor` update so a change
    /// is noticed without waiting for the next poll.
    public func refresh() async {
        guard wanted else { return }
        await reconcile()
    }

    // MARK: Reconciling

    /// Makes the set of listeners match the set of addresses. Passes run one after another, never
    /// interleaved, and each caller returns when its own pass is done.
    private func reconcile() async {
        let previous = lastPass
        let pass = Task {
            await previous?.value
            await self.reconcileOnce()
        }
        lastPass = pass
        await pass.value
    }

    private func reconcileOnce() async {
        var desired: [String] = []
        if wanted {
            for address in addresses() where !desired.contains(address) { desired.append(address) }
        }
        for address in bound.keys where !desired.contains(address) {
            await unbind(address)
        }
        var lastError: String?
        for address in desired where bound[address] == nil {
            do {
                let listener = try await transport.listen(on: .address(address, port: port))
                nextBindingID += 1
                let id = nextBindingID
                bound[address] = Bound(id: id, listener: listener, pumps: pumps(for: listener, address: address, id: id))
            } catch {
                lastError = "\(address): \(error)"
            }
        }
        let up = desired.filter { bound[$0] != nil }
        if !wanted {
            setState(.stopped)
        } else if desired.isEmpty {
            setState(.waitingForTailscale)
        } else if let first = up.first, let listener = bound[first]?.listener {
            setState(.listening(addresses: up, port: listener.port))
        } else {
            setState(.failed(lastError ?? "could not listen"))
        }
    }

    private func pumps(for listener: any TransportListener, address: String, id: UInt64) -> [Task<Void, Never>] {
        let connections = connectionContinuation
        let refusals = refusalContinuation
        let accept = Task { [weak self] in
            do {
                for try await connection in listener.connections { connections.yield(connection) }
            } catch {
                // The listener died (its interface went away, say); the next pass rebinds or waits.
            }
            guard !Task.isCancelled else { return }
            await self?.listenerEnded(address, id: id)
        }
        let refused = Task {
            for await address in listener.refusedHandshakes { refusals.yield(address) }
        }
        return [accept, refused]
    }

    private func listenerEnded(_ address: String, id: UInt64) async {
        // Only if it is still the listener we hold for that address: a pass may have replaced it.
        guard bound[address]?.id == id else { return }
        await unbind(address)
        await reconcile()
    }

    private func unbind(_ address: String) async {
        guard let entry = bound.removeValue(forKey: address) else { return }
        for pump in entry.pumps { pump.cancel() }
        await entry.listener.stop()
    }

    private func setState(_ newState: State) {
        guard newState != state else { return }
        state = newState
        stateContinuation.yield(newState)
    }
}
