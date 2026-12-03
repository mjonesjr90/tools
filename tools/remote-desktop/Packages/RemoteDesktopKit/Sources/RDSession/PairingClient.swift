import Foundation
import RDProtocol
import RDSecurity
import RDTransport

public enum PairingError: Error, Sendable, Equatable {
    /// Could not connect: Tailscale off on the phone, the Mac asleep, the wrong network.
    case unreachable(String)
    /// The Mac that answered is not the one in the code.
    case agentIdentityMismatch
    /// The Mac said no (expired, bad token, …). A Mac that hangs up without an answer is
    /// reported as `.refused(.notPairing)`: that is what an expired or already used code looks like.
    case refused(PairResult.Failure)
    case timedOut
    case protocolError(String)
}

/// How this device introduces itself when pairing.
public struct DeviceInfo: Sendable, Equatable {
    public var name: String
    public var model: String
    public var appVersion: String

    public init(name: String, model: String, appVersion: String) {
        self.name = name
        self.model = model
        self.appVersion = appVersion
    }
}

/// The client's side of pairing: the whole exchange of docs/M3-DESIGN.md §3.2 in one call.
public enum PairingClient {
    /// Connects to the agent in `payload` with TLS pinned to its fingerprint, presents `identity`,
    /// sends the token and waits for the answer.
    ///
    /// - Parameters:
    ///   - makeTransport: Builds the transport from the pinned TLS configuration. Tests pass an in-memory one.
    ///   - timeout: For the whole exchange.
    /// - Returns: The host to store. Nothing is stored here. If a stored host has the same `id`,
    ///   replace it.
    public static func pair(
        with payload: PairingPayload, identity: TLSIdentity, device: DeviceInfo,
        makeTransport: @Sendable (TLSConfiguration) -> any Transport = { QUICTransport(tls: $0) },
        timeout: Duration = .seconds(10)
    ) async throws(PairingError) -> PairedHost {
        let transport = makeTransport(.client(identity: identity, pinning: payload.fingerprint))
        let outcome: Result<PairedHost, PairingError>
        do {
            outcome = try await withTimeout(timeout) {
                await exchange(with: payload, device: device, transport: transport)
            }
        } catch {
            throw .timedOut
        }
        return try outcome.get()
    }

    private static func exchange(
        with payload: PairingPayload, device: DeviceInfo, transport: any Transport
    ) async -> Result<PairedHost, PairingError> {
        // The address first; the MagicDNS name only if the address cannot be reached.
        var hosts = [payload.address]
        if let hostName = payload.hostName, !hostName.isEmpty { hosts.append(hostName) }
        var connection: (any TransportConnection)?
        var lastError = "no address"
        for host in hosts {
            do {
                connection = try await transport.connect(to: Endpoint(host: host, port: payload.port))
                break
            } catch TransportError.peerNotTrusted {
                return .failure(.agentIdentityMismatch)
            } catch is CancellationError {
                return .failure(.timedOut)
            } catch {
                lastError = String(describing: error)
            }
        }
        guard let connection else { return .failure(.unreachable(lastError)) }
        // The transport has already pinned the certificate; this also holds for transports that cannot.
        guard connection.peerFingerprint == payload.fingerprint else {
            await connection.close(.unauthorized)
            return .failure(.agentIdentityMismatch)
        }

        let result: Result<PairResult, PairingError>
        do {
            result = .success(try await ask(connection, payload: payload, device: device))
        } catch let error as ControlCodecError {
            result = .failure(.protocolError(String(describing: error)))
        } catch let error as FrameDecodingError {
            result = .failure(.protocolError(String(describing: error)))
        } catch is CancellationError {
            result = .failure(.timedOut)
        } catch {
            // The agent hung up without answering. In TLS 1.3 that is also how a refused
            // certificate looks: no pairing window was open.
            result = .failure(.refused(.notPairing))
        }
        await connection.close(.normal)

        switch result {
        case .failure(let error):
            return .failure(error)
        case .success(let answer):
            guard answer.ok else { return .failure(.refused(answer.failure ?? .denied)) }
            return .success(host(from: answer, payload: payload))
        }
    }

    private static func ask(
        _ connection: any TransportConnection, payload: PairingPayload, device: DeviceInfo
    ) async throws -> PairResult {
        let stream = try await connection.openStream(.pairing, direction: .bidirectional)
        let request = PairRequest(
            token: payload.token.base64URL, deviceName: device.name, deviceModel: device.model,
            appVersion: device.appVersion)
        try await stream.send(Data(try PairingCodec.encode(.pairRequest(request)).encoded()))
        var decoder = FrameDecoder(maxPayloadSize: PairingCodec.maxPayloadSize)
        while true {
            let chunk = try await stream.receive(atMost: 2 * PairingCodec.maxPayloadSize)
            for frame in try decoder.append(chunk.data) {
                guard frame.kind != nil else { continue }
                if case .pairResult(let answer) = try PairingCodec.decode(frame) {
                    // Our half of the stream is done; the agent closes once it sees this.
                    try? await stream.send(Data(), endOfStream: true)
                    return answer
                }
            }
            if chunk.endOfStream { throw TransportError.streamClosed }
        }
    }

    static func host(from answer: PairResult, payload: PairingPayload, now: Date = Date()) -> PairedHost {
        // The address that just worked first, then what the agent says it listens on, then the name.
        var addresses = [payload.address]
        for address in (answer.addresses ?? []).prefix(4) + [answer.hostName ?? payload.hostName].compactMap({ $0 })
        where !address.isEmpty && address.utf8.count <= 253 && !addresses.contains(address) {
            addresses.append(address)
        }
        let name = [answer.agentName, payload.agentName].compactMap { $0 }.first { !$0.isEmpty } ?? "Mac"
        return PairedHost(
            // An agent without an ID is still one Mac: file it under its certificate.
            id: answer.agentID.flatMap { $0.isEmpty ? nil : $0 } ?? payload.fingerprint.hex,
            name: String(name.prefix(PairedDevice.maxNameLength)), addresses: addresses, port: payload.port,
            fingerprint: payload.fingerprint, pairedAt: now)
    }
}
