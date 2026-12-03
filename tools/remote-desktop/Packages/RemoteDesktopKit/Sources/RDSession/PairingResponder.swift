import Foundation
import RDProtocol
import RDSecurity
import RDTransport

/// What the agent tells a device that pairs with it.
public struct AgentInfo: Sendable, Equatable {
    /// A UUID the agent keeps (in `UserDefaults`). The client files the paired host under it.
    public var id: String
    /// The Mac's name, for the client's list.
    public var name: String
    /// The Tailscale addresses the agent listens on, IPv4 first.
    public var addresses: [String]
    /// The agent's MagicDNS name.
    public var hostName: String?

    public init(id: String, name: String, addresses: [String], hostName: String? = nil) {
        self.id = id
        self.name = name
        self.addresses = addresses
        self.hostName = hostName
    }
}

/// The agent's side of pairing: serves the one unpaired connection it is given
/// (docs/M3-DESIGN.md §3.2).
///
/// It waits for a `pairRequest` on a pairing stream, asks the `PairingAuthority`, answers with a
/// `pairResult` and closes the connection. Nothing else on the connection is served: other
/// streams are ignored, and a connection gets exactly one attempt.
public actor PairingResponder {
    private let connection: any TransportConnection
    private let authority: PairingAuthority
    private let agent: AgentInfo
    private let node: TailscalePeer?
    private let timeout: Duration
    private let wrongTokenDelay: Duration
    private let closeGrace: Duration
    private var started = false

    /// - Parameters:
    ///   - node: The Tailscale node the connection came from (from admission), stored with the device.
    ///   - timeout: How long the device has to send its request.
    ///   - wrongTokenDelay: How long a wrong token waits for its answer.
    ///   - closeGrace: After answering, how long to wait for the device to hang up before closing,
    ///     so the answer has time to arrive.
    public init(
        connection: any TransportConnection, authority: PairingAuthority, agent: AgentInfo, node: TailscalePeer? = nil,
        timeout: Duration = .seconds(5), wrongTokenDelay: Duration = .seconds(1), closeGrace: Duration = .seconds(2)
    ) {
        self.connection = connection
        self.authority = authority
        self.agent = agent
        self.node = node
        self.timeout = timeout
        self.wrongTokenDelay = wrongTokenDelay
        self.closeGrace = closeGrace
    }

    /// Serves the connection and closes it. Call once.
    /// - Returns: The new device, or why there is none. `.noRequest` covers everything that is
    ///   not an answer from the authority: no request in time, a malformed or oversized one, or
    ///   the device hanging up.
    public func run() async -> Result<PairedDevice, PairingFailure> {
        guard !started else { return .failure(.noRequest) }
        started = true
        let connection = connection
        let received = try? await withTimeout(timeout) { try await Self.receiveRequest(on: connection) }
        guard let received else {
            await connection.close(.unauthorized)
            return .failure(.noRequest)
        }
        // The certificate seen in TLS is the device's identity; nothing in the message is.
        guard let fingerprint = connection.peerFingerprint, let token = PairingToken(base64URL: received.request.token)
        else {
            return await finish(.failure(connection.peerFingerprint == nil ? .notPairing : .badToken), on: received.stream)
        }
        let result = await authority.redeem(
            token, fingerprint: fingerprint, name: received.request.deviceName, model: received.request.deviceModel,
            node: node)
        return await finish(result, on: received.stream)
    }

    private func finish(
        _ result: Result<PairedDevice, PairingFailure>, on stream: any TransportStream
    ) async -> Result<PairedDevice, PairingFailure> {
        let answer: PairResult
        switch result {
        case .success:
            answer = PairResult(
                ok: true, agentID: agent.id, agentName: agent.name, addresses: agent.addresses, hostName: agent.hostName)
        case .failure(let failure):
            if failure == .badToken || failure == .tooManyAttempts {
                try? await Task.sleep(for: wrongTokenDelay)
            }
            answer = .refused(Self.wireFailure(failure))
        }
        if let frame = try? PairingCodec.encode(.pairResult(answer)) {
            try? await stream.send(Data(frame.encoded()), endOfStream: true)
            // Closing right away can overtake the answer; the device hangs up once it has read it.
            _ = try? await withTimeout(closeGrace) {
                while try await !stream.receive(atMost: 1024).endOfStream {}
            }
        }
        await connection.close(result.isSuccess ? .normal : .unauthorized)
        return result
    }

    private static func wireFailure(_ failure: PairingFailure) -> PairResult.Failure {
        switch failure {
        case .badToken: .badToken
        case .expired: .expired
        case .tooManyAttempts: .tooManyAttempts
        case .notPairing: .notPairing
        case .full: .full
        case .storeFailed, .noRequest: .denied
        }
    }

    /// The first `pairRequest` on the first pairing stream. Other streams are left unread.
    private static func receiveRequest(
        on connection: any TransportConnection
    ) async throws -> (request: PairRequest, stream: any TransportStream) {
        for try await stream in connection.inboundStreams {
            guard try await stream.readKindByte() == StreamKind.pairing.rawValue else { continue }
            var decoder = FrameDecoder(maxPayloadSize: PairingCodec.maxPayloadSize)
            while true {
                let chunk = try await stream.receive(atMost: 2 * PairingCodec.maxPayloadSize)
                for frame in try decoder.append(chunk.data) {
                    // A frame kind or message type this build doesn't know is skipped.
                    guard frame.kind != nil else { continue }
                    if case .pairRequest(let request) = try PairingCodec.decode(frame) { return (request, stream) }
                }
                if chunk.endOfStream { throw TransportError.streamClosed }
            }
        }
        throw TransportError.connectionClosed
    }
}

extension Result {
    fileprivate var isSuccess: Bool {
        if case .success = self { true } else { false }
    }
}
