import Foundation
import Testing
@testable import RDProtocol

private let secret = "hunter2-do-not-log"
private let png = Data([0x89, 0x50, 0x4E, 0x47]) + Data(repeating: 0xAB, count: 300)
private let rtf = Data("{\\rtf1 \(secret)}".utf8)

private func content(text: Bool = true, rtf withRTF: Bool = true, image: ClipboardType? = .png) -> ClipboardContent {
    ClipboardContent(
        text: text ? secret : nil, rtf: withRTF ? rtf : nil,
        image: image.map { ClipboardContent.Representation(type: $0, data: png) })
}

/// A body built by hand, so tests can write what the encoder never would.
private func body(
    format: UInt8 = 1, reason: UInt8 = 0, sequence: UInt32 = 7, count: UInt8? = nil,
    _ representations: [(type: UInt8, declared: Int?, bytes: [UInt8])]
) -> Data {
    var writer = ByteWriter()
    writer.write(format)
    writer.write(reason)
    writer.write(sequence)
    writer.write(count ?? UInt8(representations.count))
    for representation in representations {
        writer.write(representation.type)
        writer.write(UInt32(representation.declared ?? representation.bytes.count))
        writer.write(contentsOf: representation.bytes)
    }
    return Data(writer.bytes)
}

@Suite struct ClipboardCodecTests {
    @Test func everyCombinationOfTypesRoundTrips() throws {
        for text in [true, false] {
            for withRTF in [true, false] {
                for image in [ClipboardType.png, .jpeg, nil] {
                    let original = content(text: text, rtf: withRTF, image: image)
                    guard !original.isEmpty else { continue }
                    let transfer = ClipboardTransfer(sequence: 0xDEAD_BEEF, reason: .requested, content: original)
                    let decoded = try ClipboardCodec.decode(ClipboardCodec.encode(transfer), limits: .init())
                    #expect(decoded == transfer)
                    #expect(decoded.content.digest == original.digest)
                }
            }
        }
    }

    @Test func theLayoutIsPinned() throws {
        let transfer = ClipboardTransfer(sequence: 0x0102_0304, content: ClipboardContent(text: "hi"))
        #expect(Array(ClipboardCodec.encode(transfer)) == [1, 0, 1, 2, 3, 4, 1, /* text */ 1, 0, 0, 0, 2, 0x68, 0x69])
        let head = try ClipboardCodec.decodeHead(ClipboardCodec.encode(transfer))
        #expect(head == ClipboardCodec.Head(sequence: 0x0102_0304, reason: .copy, count: 1))
    }

    @Test func accessorsAndSummary() {
        let all = content()
        #expect(all.text == secret)
        #expect(all.rtf == rtf)
        #expect(all.image?.type == .png)
        #expect(all.summary.types == [1, 2, 3])
        #expect(all.summary.bytes == [secret.utf8.count, rtf.count, png.count])
        #expect(ClipboardSummary(types: [1, 3], bytes: [1229, 340 * 1024]).description == "text 1.2 KB + png 340 KB")
        #expect(ClipboardSummary(types: [4, 9], bytes: [3 << 20, 12]).description == "jpeg 3.0 MB + type9 12 B")
        #expect(ClipboardContent().isEmpty)
        #expect(ClipboardContent(text: "", rtf: Data(), image: .init(type: .text, data: png)).isEmpty)
    }

    @Test func theDigestTellsContentAndFormApart() {
        #expect(content().digest == content().digest)
        #expect(content().digest != content(rtf: false).digest)
        #expect(content(image: .png).digest != content(image: .jpeg).digest)
        #expect(ClipboardContent(text: "a").digest != ClipboardContent(text: "b").digest)
        #expect(content().digest.bytes.count == 32)
        #expect(content().digest.description.count == 8)
    }

    @Test func unknownTypesAreSkippedByTheirLength() throws {
        let data = body([(9, nil, [1, 2, 3]), (1, nil, Array("ok".utf8)), (5, nil, Array("<b>".utf8))])
        let decoded = try ClipboardCodec.decode(data, limits: .init())
        #expect(decoded.content == ClipboardContent(text: "ok"))
        #expect(decoded.sequence == 7)
        // Only unknown types: nothing we can use.
        #expect(throws: ClipboardCodecError.unsupported) {
            try ClipboardCodec.decode(body([(9, nil, [1, 2, 3])]), limits: .init())
        }
    }

    @Test func anUnknownReasonIsACopyAndAnUnknownFormatFails() throws {
        #expect(try ClipboardCodec.decode(body(reason: 9, [(1, nil, [0x61])]), limits: .init()).reason == .copy)
        #expect(throws: ClipboardCodecError.unknownFormat(2)) {
            try ClipboardCodec.decode(body(format: 2, [(1, nil, [0x61])]), limits: .init())
        }
    }

    @Test func capsHoldAtTheirBoundary() throws {
        let limits = ClipboardLimits(maxTextBytes: 4, maxRTFBytes: 5, maxImageBytes: 6)
        let fits = body([(1, nil, Array("abcd".utf8)), (2, nil, [1, 2, 3, 4, 5]), (3, nil, [1, 2, 3, 4, 5, 6])])
        #expect(try ClipboardCodec.decode(fits, limits: limits).content.summary.bytes == [4, 5, 6])
        #expect(fits.count <= limits.maxTransferBytes)
        #expect(throws: ClipboardCodecError.tooLarge(.text)) {
            try ClipboardCodec.decode(body([(1, nil, Array("abcde".utf8))]), limits: limits)
        }
        #expect(throws: ClipboardCodecError.tooLarge(.rtf)) {
            try ClipboardCodec.decode(body([(2, nil, [1, 2, 3, 4, 5, 6])]), limits: limits)
        }
        #expect(throws: ClipboardCodecError.tooLarge(.jpeg)) {
            try ClipboardCodec.decode(body([(4, nil, [1, 2, 3, 4, 5, 6, 7])]), limits: limits)
        }
        #expect(throws: ClipboardCodecError.tooLarge(.png)) {
            try ClipboardCodec.decode(body([(3, nil, [1])]), limits: .textOnly)
        }
    }

    @Test func malformedBodiesAreRefused() {
        let limits = ClipboardLimits()
        #expect(throws: ClipboardCodecError.badCount(0)) { try ClipboardCodec.decode(body([]), limits: limits) }
        #expect(throws: ClipboardCodecError.badCount(9)) {
            try ClipboardCodec.decode(body(count: 9, [(1, nil, [0x61])]), limits: limits)
        }
        #expect(throws: ClipboardCodecError.duplicateType(.text)) {
            try ClipboardCodec.decode(body([(1, nil, [0x61]), (1, nil, [0x62])]), limits: limits)
        }
        #expect(throws: ClipboardCodecError.duplicateType(.jpeg)) {
            try ClipboardCodec.decode(body([(3, nil, [1]), (4, nil, [2])]), limits: limits)
        }
        #expect(throws: ClipboardCodecError.invalidText) {
            try ClipboardCodec.decode(body([(1, nil, [0xFF, 0xFE])]), limits: limits)
        }
        #expect(throws: ClipboardCodecError.invalidText) {
            try ClipboardCodec.decode(body([(1, nil, [0x61, 0, 0x62])]), limits: limits)
        }
        #expect(throws: ClipboardCodecError.trailingBytes(2)) {
            try ClipboardCodec.decode(body([(1, nil, [0x61])]) + Data([1, 2]), limits: limits)
        }
        // A length that claims more than the body holds, however large, is caught before anything is copied.
        #expect(throws: ClipboardCodecError.truncated) {
            try ClipboardCodec.decode(body([(1, 0xFFFF_FFFF, [0x61])]), limits: limits)
        }
        #expect(throws: ClipboardCodecError.truncated) {
            try ClipboardCodec.decode(body(count: 2, [(1, nil, [0x61])]), limits: limits)
        }
    }

    @Test func aBodyCutAnywhereNeverDecodes() {
        let whole = ClipboardCodec.encode(ClipboardTransfer(sequence: 3, content: content()))
        for length in 0..<whole.count {
            #expect(throws: ClipboardCodecError.self) {
                try ClipboardCodec.decode(whole.prefix(length), limits: .init())
            }
        }
    }

    @Test func aSliceOfALargerBufferDecodes() throws {
        let whole = ClipboardCodec.encode(ClipboardTransfer(sequence: 3, content: content()))
        let padded = Data([9, 9, 9]) + whole
        #expect(try ClipboardCodec.decode(padded.dropFirst(3), limits: .init()).content == content())
    }

    @Test func randomBytesNeverCrash() {
        var generator = SystemRandomNumberGenerator()
        let limits = ClipboardLimits(maxTextBytes: 64, maxRTFBytes: 64, maxImageBytes: 64)
        for _ in 0..<5000 {
            var bytes = (0..<Int.random(in: 0...96, using: &generator)).map { _ in UInt8.random(in: 0...255, using: &generator) }
            // Half the time start from a plausible head, so the loop is reached.
            if bytes.count >= 7, Bool.random(using: &generator) {
                bytes[0] = 1
                bytes[6] = UInt8.random(in: 0...9, using: &generator)
            }
            if let transfer = try? ClipboardCodec.decode(Data(bytes), limits: limits) {
                #expect(!transfer.content.isEmpty)
                #expect(transfer.content.summary.totalBytes <= 192)
            }
        }
    }
}

@Suite struct ClipboardLimitsTests {
    @Test func fitDropsWhatIsOverItsCap() {
        let all = content()
        let whole = ClipboardLimits().fit(all)
        #expect(whole.content == all && whole.dropped.isEmpty)

        let noRTF = ClipboardLimits(maxRTFBytes: rtf.count - 1).fit(all)
        #expect(noRTF.content?.summary.types == [1, 3])
        #expect(noRTF.dropped == [.rtf])

        let noImage = ClipboardLimits(maxImageBytes: png.count - 1).fit(all)
        #expect(noImage.content?.summary.types == [1, 2])
        #expect(noImage.dropped == [.png])

        let textOnly = ClipboardLimits.textOnly.fit(all)
        #expect(textOnly.content == ClipboardContent(text: secret))
        #expect(textOnly.dropped == [.rtf, .png])

        let nothing = ClipboardLimits.textOnly.fit(content(text: false))
        #expect(nothing.content == nil && nothing.dropped == [.rtf, .png])
    }

    @Test func defaultsAndIntersection() {
        let limits = ClipboardLimits()
        #expect(limits.maxTextBytes == 1 << 20 && limits.maxRTFBytes == 2 << 20 && limits.maxImageBytes == 8 << 20)
        #expect(limits.maxTransferBytes == (11 << 20) + 7 + 40)
        let cellular = limits.intersection(ClipboardLimits(maxTextBytes: 4 << 20, maxImageBytes: 1 << 20))
        #expect(cellular == ClipboardLimits(maxTextBytes: 1 << 20, maxRTFBytes: 2 << 20, maxImageBytes: 1 << 20))
    }

    @Test func whatFitsAlwaysDecodesUnderTheSameLimits() throws {
        let limits = ClipboardLimits(maxTextBytes: 1000, maxRTFBytes: 10, maxImageBytes: 1000)
        let fitted = try #require(limits.fit(content()).content)
        let data = ClipboardCodec.encode(ClipboardTransfer(sequence: 1, content: fitted))
        #expect(try ClipboardCodec.decode(data, limits: limits).content == fitted)
        #expect(data.count <= limits.maxTransferBytes)
    }
}

/// Logging never includes clipboard contents (PLAN §4): the types cannot print them.
@Suite struct ClipboardRedactionTests {
    private func leaks(_ text: String) -> Bool {
        text.contains(secret) || text.contains("hunter") || text.contains("rtf1") || text.contains("171") || text.contains("0xab")
            || text.lowercased().contains("abab")
    }

    @Test func nothingPrintsItsBytes() {
        let all = content()
        let transfer = ClipboardTransfer(sequence: 5, content: all)
        let values: [Any] = [all, transfer, all.representations[0], all.representations, Optional(all) as Any, [transfer]]
        for value in values {
            var dumped = ""
            dump(value, to: &dumped)
            for text in [String(describing: value), String(reflecting: value), "\(value)", dumped] {
                #expect(!leaks(text), "\(text)")
                #expect(text.contains("KB") || text.contains(" B"))
            }
        }
        #expect(String(describing: transfer) == "seq 5 copy: \(all.summary)")
        #expect(!leaks(String(describing: all.digest)))
    }

    @Test func errorsCarryNoContent() {
        do {
            _ = try ClipboardCodec.decode(body([(1, nil, Array(secret.utf8) + [0])]), limits: .init())
            Issue.record("should not decode")
        } catch {
            #expect(!leaks(String(describing: error)) && !leaks(String(reflecting: error)))
        }
    }
}
