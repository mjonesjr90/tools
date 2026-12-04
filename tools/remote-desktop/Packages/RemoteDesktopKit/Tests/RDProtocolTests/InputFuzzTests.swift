import Testing
@testable import RDProtocol

@Suite struct InputFuzzTests {
    @Test(arguments: 0..<50 as Range<UInt64>)
    func randomBytesNeverTrap(seed: UInt64) {
        var rng = SplitMix64(seed: seed)
        for _ in 0..<400 {
            var payload = (0..<Int.random(in: 0...40, using: &rng)).map { _ in UInt8.random(in: 0...255, using: &rng) }
            // Bias the type byte toward real events so the bodies get exercised.
            if !payload.isEmpty, Bool.random(using: &rng) {
                payload[0] = [0x01, 0x02, 0x03, 0x04, 0x05, 0x06, 0x07, 0x81, 0x82].randomElement(using: &rng)!
            }
            let frame = Frame(kind: .input, payload: payload)
            if let decoded = try? InputCodec.decodeEvent(frame) {
                // Whatever decodes also re-encodes to something that decodes to the same event.
                let again = try? InputCodec.decodeEvent(InputCodec.encode(decoded.event, seq: decoded.seq))
                #expect(again?.event == decoded.event)
            }
            _ = try? InputCodec.decodeReport(frame)
            if let shape = try? InputCodec.decodeShape(frame) {
                #expect((try? InputCodec.decodeShape(InputCodec.encode(shape))) == shape)
            }
        }
    }
}
