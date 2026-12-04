import CoreMedia
import CoreVideo
import Foundation
import RDMedia
import RDProtocol
@_spi(Insecure) import RDSecurity
import RDTransport
import Synchronization
import Testing
@testable import RDSession

/// Rate control through both sessions over an in-memory link that can be slowed down
/// (docs/M4-DESIGN.md §4.4). The fake source plays a busy screen: it emits in real time what its
/// "encoder" is set to. The controller's timers are shortened so a test takes a second or two.
@Suite struct RateControlSessionTests {
    /// The viewer the M4 app will be: HEVC first, draws its own pointer, wants the agent's stats.
    static let m4Hello = Hello(
        deviceName: "Test iPhone", deviceModel: "iPhone18,1", appVersion: "0.4",
        capabilities: Capabilities(
            videoCodecs: ["hevc", "h264"], maxVideoWidth: 2868, maxVideoHeight: 1320,
            features: ["input", Capabilities.cursorFeature, Capabilities.agentStatsFeature]))
    /// The viewer the installed M3 phone is.
    static let m3Hello = Hello(
        deviceName: "Test iPhone", deviceModel: "iPhone18,1", appVersion: "0.3",
        capabilities: Capabilities(maxVideoWidth: 2868, maxVideoHeight: 1320, features: ["input"]))

    static func quickTuning() -> RateController.Tuning {
        var tuning = RateController.Tuning()
        tuning.keyframeGrace = .milliseconds(150)
        tuning.decreaseHoldOff = .milliseconds(250)
        tuning.increaseHoldOff = .milliseconds(500)
        tuning.quietBeforeIncrease = .milliseconds(200)
        tuning.increaseInterval = .milliseconds(150)
        tuning.scaleDownAfter = .milliseconds(600)
        tuning.overuseGap = .milliseconds(500)
        return tuning
    }

    static func agent(
        _ policy: RateControlPolicy, codecs: [String] = ["h264"], features: [String] = []
    ) -> AgentSession.Configuration {
        var policy = policy
        if policy.isAdaptive {
            policy.interval = .milliseconds(50)
            policy.tuning = quickTuning()
        }
        var configuration = AgentSession.Configuration(
            agentName: "Test Mac",
            capabilities: Capabilities(videoCodecs: codecs, maxVideoWidth: 3840, maxVideoHeight: 2160, features: features),
            sessionID: "s-1", rejectGrace: .milliseconds(200), inputStatusPollInterval: .milliseconds(20))
        configuration.statsInterval = .milliseconds(100)
        configuration.rateControl = policy
        return configuration
    }

    /// A streaming pair whose agent sends through `link`.
    struct Pair {
        let link: ThrottledTransport
        let source: FakeVideoSource
        let agent: AgentSession
        let client: ClientSession
        let run: Task<SessionEndReason, Never>
        let harness: Harness
        let drain: Task<Void, Never>

        static func start(
            _ policy: RateControlPolicy, hello: Hello = m4Hello, request: StartVideo = Samples.start,
            codecs: [String] = ["h264"], features: [String] = [], link: ThrottledTransport.Link = .unlimited,
            pipelined: Bool = true
        ) async throws -> Pair {
            let memory = InMemoryTransport()
            let throttled = ThrottledTransport(memory, link: link)
            let source = FakeVideoSource()
            let harness = try await Harness.start(
                listenOn: throttled, configuration: RateControlSessionTests.agent(policy, codecs: codecs, features: features),
                source: source)
            var configuration = Samples.client(hello: hello, video: request)
            configuration.pipelineStart = pipelined
            let client = ClientSession(transport: memory, endpoint: harness.endpoint, configuration: configuration)
            let run = Task { await client.run() }
            try await eventually { if case .streaming = await client.state { true } else { false } }
            // Something has to read the frames, or the client's buffer fills and it asks for keyframes.
            let frames = client.frames
            let drain = Task { for await _ in frames {} }
            return Pair(
                link: throttled, source: source, agent: try await harness.agent.value, client: client, run: run,
                harness: harness, drain: drain)
        }

        func finish() async throws {
            await source.stopPumping()
            await client.stop()
            _ = try await within { await run.value }
            _ = try await within { try await harness.agentResult.value }
            await harness.listener.stop()
            drain.cancel()
        }
    }

    // MARK: Fixed

    @Test func theFixedPolicyLeavesTheSourceAlone() async throws {
        let pair = try await Pair.start(.fixed, hello: Self.m3Hello)
        await pair.source.startPumping()
        let stats = try await firstEvent(in: pair.agent.agentStats) { $0.encodedFps > 0 ? $0 : nil }
        #expect(stats.state == "fixed" && stats.targetBitrate == 8_000_000 && stats.scale == 1 && stats.reason == nil)
        #expect(await pair.source.rateChanges.isEmpty)
        // The request reached the source as the viewer sent it.
        #expect(await pair.source.startRequests == [Samples.start])
        #expect(await pair.agent.videoRate == nil)
        try await pair.finish()
    }

    // MARK: Negotiation

    @Test func codecAndCursorAreSettledBeforeTheSourceSeesTheRequest() async throws {
        // An M4 viewer asks for HEVC and its own pointer; this agent can encode HEVC but has no pointer shapes.
        let wish = StartVideo(codec: "hevc", maxWidth: 1920, maxHeight: 1200, fps: 30, cursor: StartVideo.cursorLocal)
        let hevc = try await Pair.start(.fixed, request: wish, codecs: ["hevc", "h264"], features: [Capabilities.cursorFeature])
        var expected = wish
        expected.cursor = nil
        #expect(await hevc.source.startRequests == [expected])
        guard case .streaming(let ack, let config) = await hevc.client.state else {
            Issue.record("not streaming")
            return
        }
        #expect(config.codec == "hevc" && config.cursor == nil)
        // Until the agent can send shapes it does not offer the feature, whatever the app listed.
        #expect(!ack.capabilities.features.contains(Capabilities.cursorFeature))
        try await hevc.finish()

        // The same viewer against an agent without an HEVC encoder gets H.264.
        let h264 = try await Pair.start(.fixed, request: wish, codecs: ["h264"])
        #expect(await h264.source.startRequests.first?.codec == "h264")
        try await h264.finish()

        // The M3 phone lists only H.264 and gets it from an agent that prefers HEVC.
        let m3 = try await Pair.start(.fixed, hello: Self.m3Hello, codecs: ["hevc", "h264"], pipelined: false)
        #expect(await m3.source.startRequests == [Samples.start])
        try await m3.finish()
    }

    // MARK: Adaptive

    @Test func theStreamStartsAtTheStartBitrateUnderEveryCeiling() async throws {
        // 1920 × 1200 at 30 fps: the quality ceiling is 4.84 Mbit/s, the first-connect start 4 Mbit/s.
        let plain = try await Pair.start(.adaptive())
        #expect(await plain.source.startRequests.first?.maxBitrate == 4_000_000)
        guard case .streaming(_, let config) = await plain.client.state else {
            Issue.record("not streaming")
            return
        }
        #expect(config.bitrate == 4_000_000 && config.fps == 30)
        #expect(await plain.agent.videoRate == VideoRate(bitrate: 4_000_000, fps: 30, scale: 1))
        try await plain.finish()

        // The app remembered a good value for this device; the viewer sends a lower ceiling of its own.
        var capped = Samples.start
        capped.maxBitrate = 2_500_000
        let remembered = try await Pair.start(.adaptive(startBitrate: 3_000_000), request: capped)
        #expect(await remembered.agent.videoRate?.bitrate == 2_500_000)
        await remembered.source.startPumping()
        // It never goes above the viewer's ceiling, however good the link.
        try await Task.sleep(for: .milliseconds(700))
        #expect(await remembered.source.rateChanges.allSatisfy { $0.bitrate <= 2_500_000 })
        #expect(await remembered.agent.videoRate?.bitrate == 2_500_000)
        try await remembered.finish()

        // The policy's own ceiling, and a start above the quality ceiling.
        let policyCap = try await Pair.start(.adaptive(maxBitrate: 1_000_000, startBitrate: 9_000_000))
        #expect(await policyCap.agent.videoRate?.bitrate == 1_000_000)
        try await policyCap.finish()
        let quality = try await Pair.start(.adaptive(startBitrate: 9_000_000))
        #expect(await quality.agent.videoRate?.bitrate == Int(Double(1920 * 1200 * 30) * 0.07))
        try await quality.finish()
    }

    @Test func theTargetFallsUnderASlowLinkAndRecoversWhenItLifts() async throws {
        // The link carries 1 Mbit/s; the stream starts at 4.
        let pair = try await Pair.start(.adaptive(), link: .init(megabitsPerSecond: 1))
        await pair.source.startPumping()
        try await eventually { (await pair.agent.videoRate?.bitrate ?? .max) < 1_000_000 }
        let low = try #require(await pair.agent.videoRate)
        #expect(low.bitrate >= 400_000 && low.scale == 1)
        // The source was told, without a restart.
        #expect(await pair.source.rateChanges.last?.bitrate ?? .max < 1_000_000)
        #expect(await pair.source.startRequests.count == 1)
        let stats = try await firstEvent(in: pair.agent.agentStats) { $0.targetBitrate < 1_000_000 ? $0 : nil }
        #expect(stats.framesSkipped > 0)
        #expect(stats.reason != nil && stats.state != "fixed")

        // The link is back: the target climbs again, to well above what the slow link allowed.
        pair.link.link = .unlimited
        try await eventually { (await pair.agent.videoRate?.bitrate ?? 0) > 1_500_000 }
        #expect(await pair.source.startRequests.count == 1)
        try await pair.finish()
    }

    @Test func theTargetNeverGrowsOnAStillScreen() async throws {
        let pair = try await Pair.start(.adaptive(startBitrate: 1_000_000))
        // A still screen: the encoder uses a twentieth of what it may.
        await pair.source.startPumping(share: 0.05)
        try await Task.sleep(for: .milliseconds(900))
        #expect(await pair.agent.videoRate?.bitrate == 1_000_000)
        #expect(await pair.source.rateChanges.isEmpty)
        // Activity: now it probes upward.
        await pair.source.startPumping(share: 1)
        try await eventually { (await pair.agent.videoRate?.bitrate ?? 0) > 1_000_000 }
        try await pair.finish()
    }

    @Test func aResolutionStepRestartsTheSourceWithAScaledBoxAndTheViewerFollows() async throws {
        // A link below the minimum bitrate: nothing but a smaller picture helps.
        let pair = try await Pair.start(.adaptive(startBitrate: 400_000), link: .init(megabitsPerSecond: 0.15))
        await pair.source.startPumping()
        try await eventually { await pair.source.startRequests.count >= 2 }
        let restart = try #require(await pair.source.startRequests.dropFirst().first)
        #expect(restart.maxWidth == 1440 && restart.maxHeight == 900)
        #expect(restart.maxBitrate == 400_000)
        // The viewer sees a new epoch at the new size, and frames keep coming.
        try await eventually {
            if case .streaming(_, let config) = await pair.client.state { config.epoch >= 1 && config.width < 1920 } else { false }
        }
        let stats = try await firstEvent(in: pair.client.agentStats) { $0.scale < 1 ? $0 : nil }
        #expect(stats.state == "floor" && stats.targetBitrate == 400_000)
        try await pair.finish()
    }

    @Test func anM3ViewerGetsBitrateControlButNoResolutionStepsAndNoStats() async throws {
        let pair = try await Pair.start(
            .adaptive(startBitrate: 400_000), hello: Self.m3Hello, link: .init(megabitsPerSecond: 0.15), pipelined: false)
        await pair.source.startPumping()
        // Long enough for several resolution steps, had they been allowed.
        try await Task.sleep(for: .milliseconds(1500))
        #expect(await pair.source.startRequests == [StartVideo(maxWidth: 1920, maxHeight: 1200, fps: 30, maxBitrate: 400_000)])
        #expect(await pair.agent.videoRate == VideoRate(bitrate: 400_000, fps: 30, scale: 1))
        // The agent measures all the same; nothing of it goes to this viewer.
        _ = try await firstEvent(in: pair.agent.agentStats) { $0.framesSkipped > 0 ? $0 : nil }
        let received = Task { for await stats in pair.client.agentStats { return stats as AgentStats? }; return nil }
        try await Task.sleep(for: .milliseconds(300))
        received.cancel()
        #expect(await received.value == nil)
        try await pair.finish()
    }

    @Test func resolutionStepsForOlderViewersCanBeSwitchedOn() async throws {
        var policy = RateControlPolicy.adaptive(startBitrate: 400_000)
        policy.scaleStepsForLegacyClients = true
        let pair = try await Pair.start(policy, hello: Self.m3Hello, link: .init(megabitsPerSecond: 0.15), pipelined: false)
        await pair.source.startPumping()
        try await eventually { await pair.source.startRequests.count >= 2 }
        // The M3 viewer follows the new `videoConfig` like any other.
        try await eventually {
            if case .streaming(_, let config) = await pair.client.state { config.epoch >= 1 && config.width == 1440 } else { false }
        }
        try await pair.finish()
    }

    @Test func agentStatsReachOnlyAViewerThatAsks() async throws {
        let pair = try await Pair.start(.adaptive())
        await pair.source.startPumping()
        let stats = try await firstEvent(in: pair.client.agentStats) { $0.encodedFps > 0 ? $0 : nil }
        #expect(stats.targetBitrate >= 400_000 && stats.targetFps == 30 && stats.scale == 1)
        #expect(stats.path == .unknown && stats.sentBitrate > 0)
        #expect(["rampUp", "steady", "backoff", "floor"].contains(stats.state))
        try await pair.finish()
    }

    // MARK: Path and network

    @Test func aRelayedPathLowersTheCeilingAtOnce() async throws {
        let pair = try await Pair.start(.adaptive())
        #expect(await pair.agent.videoRate?.bitrate == 4_000_000)
        await pair.agent.setPath(.relay, relayRegion: "nyc")
        #expect(await pair.agent.videoRate?.bitrate == 3_000_000)
        #expect(await pair.source.rateChanges == [VideoRate(bitrate: 3_000_000, fps: 30)])
        await pair.source.startPumping()
        let stats = try await firstEvent(in: pair.client.agentStats) { $0.path == .relay ? $0 : nil }
        #expect(stats.relayRegion == "nyc" && stats.targetBitrate <= 3_000_000)
        // Direct again: the ceiling is back, and the rate climbs to it by probing, not by a jump.
        await pair.agent.setPath(.direct)
        #expect(await pair.agent.videoRate?.bitrate ?? .max <= 3_250_000)
        try await eventually { (await pair.agent.videoRate?.bitrate ?? 0) > 3_250_000 }
        try await pair.finish()
    }

    @Test func aPathKnownBeforeTheStreamSetsItsStart() async throws {
        let memory = InMemoryTransport()
        let source = FakeVideoSource(startDelay: .milliseconds(100))
        let harness = try await Harness.start(listenOn: memory, configuration: Self.agent(.adaptive()), source: source)
        let client = ClientSession(
            transport: memory, endpoint: harness.endpoint, configuration: Samples.client(hello: Self.m4Hello, video: Samples.start))
        let run = Task { await client.run() }
        // The app's first Tailscale poll answers while capture is still starting.
        let agent = try await harness.agent.value
        await agent.setPath(.relay)
        try await eventually { if case .streaming = await client.state { true } else { false } }
        #expect(await agent.videoRate?.bitrate == 3_000_000)
        await client.stop()
        _ = try await within { await run.value }
        _ = try await within { try await harness.agentResult.value }
        await harness.listener.stop()
    }

    @Test func theViewersNetworkSetsCeilings() async throws {
        // A raw viewer, to send the `ClientStats` fields the M4 app will.
        let memory = InMemoryTransport()
        let source = FakeVideoSource()
        let harness = try await Harness.start(
            listenOn: memory, configuration: Self.agent(.adaptive(startBitrate: 9_000_000), codecs: ["h264"]), source: source)
        let connection = try await memory.connect(to: harness.endpoint)
        let control = FramedStream(try await connection.openStream(.control, direction: .bidirectional))
        try await control.send(.hello(Self.m4Hello))
        // 2400 × 1500 at 60 fps: the quality ceiling is 15.1 Mbit/s.
        try await control.send(.startVideo(StartVideo(maxWidth: 2400, maxHeight: 1500, fps: 60)))
        let agent = try await harness.agent.value
        try await eventually { await agent.videoRate != nil }
        #expect(await agent.videoRate == VideoRate(bitrate: 9_000_000, fps: 60, scale: 1))

        try await control.send(.stats(ClientStats(network: "cellular", constrained: false)))
        try await eventually { await agent.videoRate?.bitrate == 8_000_000 }
        // Low Data Mode: 1.5 Mbit/s, and 30 fps.
        try await control.send(.stats(ClientStats(network: "cellular", constrained: true)))
        try await eventually { await agent.videoRate == VideoRate(bitrate: 1_500_000, fps: 30, scale: 1) }
        #expect(await source.rateChanges.last == VideoRate(bitrate: 1_500_000, fps: 30))
        // Back on Wi-Fi: the ceilings are gone; nothing jumps up by itself.
        try await control.send(.stats(ClientStats(network: "wifi", constrained: false)))
        try await Task.sleep(for: .milliseconds(200))
        #expect(await agent.videoRate?.bitrate == 1_500_000)
        await connection.close(.normal)
        _ = try await within { try await harness.agentResult.value }
        await harness.listener.stop()
    }

    @Test func theClientSessionReportsItsNetwork() async throws {
        // Known before the stream: it travels with the first stats.
        let memory = InMemoryTransport()
        let source = FakeVideoSource()
        let harness = try await Harness.start(
            listenOn: memory, configuration: Self.agent(.adaptive(startBitrate: 9_000_000)), source: source)
        let client = ClientSession(
            transport: memory, endpoint: harness.endpoint,
            configuration: Samples.client(hello: Self.m4Hello, video: StartVideo(maxWidth: 2400, maxHeight: 1500, fps: 60)))
        await client.setNetwork("cellular", constrained: false)
        let run = Task { await client.run() }
        let agent = try await harness.agent.value
        try await eventually { await agent.videoRate?.bitrate == 8_000_000 }
        #expect(await client.videoStats.network == "cellular")
        #expect(await client.videoStats.constrained == false)

        // A change while streaming is sent at once, not with the next second's stats.
        await client.setNetwork("cellular", constrained: true)
        try await eventually { await agent.videoRate == VideoRate(bitrate: 1_500_000, fps: 30, scale: 1) }
        // Unknown again: the ceilings go, and the same value twice sends nothing new.
        await client.setNetwork(nil, constrained: false)
        await client.setNetwork(nil, constrained: false)
        try await Task.sleep(for: .milliseconds(150))
        #expect(await agent.videoRate?.bitrate == 1_500_000)
        #expect(await client.videoStats.network == nil)

        await client.stop()
        _ = try await within { await run.value }
        _ = try await within { try await harness.agentResult.value }
        await harness.listener.stop()
    }

    // MARK: Real QUIC, real encoder

    /// HEVC from the hardware encoder, through both sessions over loopback QUIC with adaptive
    /// rate control on a slowed link, into sample buffers on the viewer's side.
    @Test func hevcFramesEndToEndOverLoopbackQUIC() async throws {
        guard VideoEncoder.isSupported(.hevc) else { return }
        let width = 640
        let height = 480
        let encoder = try VideoEncoder(configuration: .init(codec: .hevc, width: width, height: height, fps: 30))
        let outputs = Mutex<[EncodedFrame]>([])
        for index in 0..<40 {
            var buffer: CVPixelBuffer?
            CVPixelBufferCreate(
                kCFAllocatorDefault, width, height, kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
                [kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary] as CFDictionary, &buffer)
            let pixelBuffer = try #require(buffer)
            CVPixelBufferLockBaseAddress(pixelBuffer, [])
            for plane in 0..<2 {
                let base = try #require(CVPixelBufferGetBaseAddressOfPlane(pixelBuffer, plane))
                memset(
                    base, Int32(plane == 0 ? 40 + index * 4 : 128),
                    CVPixelBufferGetBytesPerRowOfPlane(pixelBuffer, plane) * CVPixelBufferGetHeightOfPlane(pixelBuffer, plane))
            }
            CVPixelBufferUnlockBaseAddress(pixelBuffer, [])
            try encoder.encode(
                pixelBuffer, timestamp: MediaTimestamp(microseconds: 1_000_000 + UInt64(index) * 33_333), forceKeyframe: index == 25
            ) { output in
                if case .frame(let frame) = output { outputs.withLock { $0.append(frame) } }
            }
        }
        encoder.finish()
        encoder.invalidate()
        let encoded = outputs.withLock { $0 }
        try #require(encoded.count == 40)

        let identity = try Fixture.identity()
        let quic = ThrottledTransport(QUICTransport(tls: .insecure(identity: identity)), link: .goodCellular)
        let source = FakeVideoSource()
        // The controller's real timers, not the shortened ones: the burst below fills the gate
        // (the test retries each refused frame), which is overuse, and with the short timers a
        // machine that stalls for a second lets the controller reach the floor and step the
        // resolution, which restarts the stream and loses the frames still to be emitted.
        var configuration = Self.agent(.adaptive(), codecs: ["hevc", "h264"])
        configuration.rateControl.tuning = RateController.Tuning()
        let harness = try await Harness.start(listenOn: quic, configuration: configuration, source: source)
        let request = StartVideo(codec: "hevc", maxWidth: width, maxHeight: height, fps: 30)
        var patient = Samples.client(hello: Self.m4Hello, video: request)
        // All 40 frames are wanted: a machine that stalls for half a second (the tests run in
        // parallel) must not make the viewer give up on one that is merely late either.
        patient.reorder = .init(maxHeld: 64, maxWait: .seconds(8))
        let client = ClientSession(
            transport: QUICTransport(tls: .insecure()), endpoint: harness.endpoint, configuration: patient)
        let run = Task { await client.run() }
        let config = try await firstEvent(in: client.events) { event -> VideoConfig? in
            if case .state(.streaming(_, let config)) = event { config } else { nil }
        }
        #expect(config.codec == "hevc")
        // The first-connect start, under the quality ceiling for this small picture (2 Mbit/s).
        #expect(config.bitrate == 2_000_000)

        let frames = client.frames
        let collector = Task { try await collectFrames(40, from: frames) }
        for frame in encoded { try await source.emitWhenPossible(frame) }
        let received = try await collector.value

        #expect(received.map(\.frameID) == Array(0..<40))
        #expect(received.allSatisfy { $0.codec == .hevc })
        #expect(received.map(\.payload) == encoded.map(\.payload))
        #expect(received.filter(\.isKeyframe).map(\.frameID) == [0, 25])
        #expect(received[0].parameterSets.count == 3)
        var factory = SampleBufferFactory()
        for frame in received { _ = try factory.makeSampleBuffer(from: frame) }
        #expect(factory.codec == .hevc)
        #expect(factory.dimensions?.width == width && factory.dimensions?.height == height)
        let format = try #require(factory.formatDescription)
        #expect(CMFormatDescriptionGetMediaSubType(format) == kCMVideoCodecType_HEVC)

        // The agent's stats arrive over QUIC too, with whatever the transport measures.
        let stats = try await firstEvent(in: client.agentStats) { $0 }
        #expect(stats.targetFps == 30 && stats.state != "fixed")
        if let rtt = stats.transportRttMs { #expect(rtt > 0 && rtt < 1000) }
        #expect(stats.retransmitPercent == nil)

        await client.stop()
        _ = try await within { await run.value }
        _ = try await within { try await harness.agentResult.value }
        await harness.listener.stop()
    }
}
