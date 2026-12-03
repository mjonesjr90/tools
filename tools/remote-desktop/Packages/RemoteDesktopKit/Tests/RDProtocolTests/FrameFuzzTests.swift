import Testing
@testable import RDProtocol

/// A small deterministic generator so a failing fuzz case can be reproduced from its seed.
struct SplitMix64: RandomNumberGenerator {
    var state: UInt64
    init(seed: UInt64) { state = seed }
    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
}

@Suite struct FrameFuzzTests {
    @Test(arguments: 0..<50 as Range<UInt64>)
    func randomFramesSplitAtRandomBoundariesRoundTrip(seed: UInt64) throws {
        var rng = SplitMix64(seed: seed)
        let frames = (0..<Int.random(in: 1...20, using: &rng)).map { _ in
            Frame(
                rawKind: UInt8.random(in: 0...255, using: &rng),
                payload: (0..<Int.random(in: 0...300, using: &rng)).map { _ in UInt8.random(in: 0...255, using: &rng) }
            )
        }
        let stream = frames.flatMap { $0.encoded() }

        var decoder = FrameDecoder()
        var decoded: [Frame] = []
        var offset = 0
        while offset < stream.count {
            let chunk = min(Int.random(in: 1...64, using: &rng), stream.count - offset)
            decoded += try decoder.append(stream[offset..<(offset + chunk)])
            offset += chunk
        }
        #expect(decoded == frames)
        #expect(decoder.bufferedByteCount == 0)
    }

    @Test(arguments: 0..<50 as Range<UInt64>)
    func garbageNeverCrashesOrBuffersWithoutBound(seed: UInt64) {
        var rng = SplitMix64(seed: seed &+ 1000)
        let limit = 1024
        var decoder = FrameDecoder(maxPayloadSize: limit)
        var fed = 0
        for _ in 0..<200 {
            let chunk = (0..<Int.random(in: 1...128, using: &rng)).map { _ in UInt8.random(in: 0...255, using: &rng) }
            fed += chunk.count
            do {
                for frame in try decoder.append(chunk) {
                    #expect(frame.payload.count <= limit)
                }
            } catch {
                // A length over the limit ends the stream; that is the correct outcome for garbage.
                return
            }
            // Whatever is buffered is at most one incomplete frame within the limit.
            #expect(decoder.bufferedByteCount < Frame.headerSize + limit)
        }
        #expect(fed > 0)
    }
}
