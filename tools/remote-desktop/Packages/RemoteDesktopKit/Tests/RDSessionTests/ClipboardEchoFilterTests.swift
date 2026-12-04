import RDProtocol
import Testing
@testable import RDSession

private let a = ClipboardContent(text: "A").digest
private let b = ClipboardContent(text: "B").digest

/// `#expect` cannot call a mutating method in place.
private func send(_ filter: inout ClipboardEchoFilter, _ digest: ClipboardDigest, changeCount: Int) -> Bool {
    filter.shouldSend(digest, changeCount: changeCount)
}

/// The table of docs/M7-DESIGN.md §5.2, step by step, with one filter per side.
@Suite struct ClipboardEchoFilterTests {
    @Test func theWalkThroughOfTheDesign() {
        var mac = ClipboardEchoFilter(baselineChangeCount: 10)
        var phone = ClipboardEchoFilter(baselineChangeCount: 40)

        // At connect nothing is worth reading on either side.
        #expect(!mac.shouldRead(changeCount: 10) && !phone.shouldRead(changeCount: 40))

        // 1. Copy "A" on the Mac: new, so it is sent, and the phone confirms.
        #expect(mac.shouldRead(changeCount: 11))
        #expect(send(&mac, a, changeCount: 11))
        #expect(!mac.shouldRead(changeCount: 11))
        // 2. The phone writes it; its count moves to 41.
        #expect(phone.shouldWrite(a, changeCount: 40))
        phone.didWrite(a, changeCount: 41)
        mac.didSend(a, changeCount: 11)
        // 3. The app comes forward: 41 is our own write. Nothing is read, so no prompt and no echo.
        #expect(!phone.shouldRead(changeCount: 41))
        // 4. Some app re-copies "A" on the phone: read, but the Mac has it.
        #expect(phone.shouldRead(changeCount: 42))
        #expect(!send(&phone, a, changeCount: 42))
        #expect(!phone.shouldRead(changeCount: 42))
        // 5. Copy "B" on the phone and send it.
        #expect(send(&phone, b, changeCount: 43))
        // 6. The Mac writes it: 11 → 12.
        #expect(mac.shouldWrite(b, changeCount: 11))
        mac.didWrite(b, changeCount: 12)
        phone.didSend(b, changeCount: 43)
        // 7. The next poll sees its own count.
        #expect(!mac.shouldRead(changeCount: 12))
        // 8. A clipboard manager rewrites "B" on the Mac.
        #expect(mac.shouldRead(changeCount: 13))
        #expect(!send(&mac, b, changeCount: 13))
        // 9. "Get Mac Clipboard" while "B" is on both: the phone need not write it again.
        #expect(!phone.shouldWrite(b, changeCount: 43))
    }

    @Test func copyingTheEarlierThingAgainIsSentAgain() {
        var mac = ClipboardEchoFilter(baselineChangeCount: 1)
        #expect(send(&mac, a, changeCount: 2))
        mac.didSend(a, changeCount: 2)
        // The phone's "B" arrives and replaces it.
        mac.didWrite(b, changeCount: 3)
        // "A" again on the Mac: the phone holds "B" now, so this is news.
        #expect(send(&mac, a, changeCount: 4))
    }

    @Test func aTransferOfTheSyncedContentIsWrittenIfTheLocalClipboardHasMovedOn() {
        var phone = ClipboardEchoFilter(baselineChangeCount: 5)
        phone.didWrite(a, changeCount: 6)
        #expect(!phone.shouldWrite(a, changeCount: 6))
        // The user copied something else on the phone and did not send it; then asks for the Mac's.
        #expect(phone.shouldWrite(a, changeCount: 7))
        #expect(phone.shouldWrite(b, changeCount: 6))
    }

    @Test func whatWasNotConfirmedIsNotTakenAsSynced() {
        var mac = ClipboardEchoFilter(baselineChangeCount: 1)
        #expect(send(&mac, a, changeCount: 2))
        // No `didSend`: the phone refused it (too large, say). The same copy again is offered again.
        #expect(send(&mac, a, changeCount: 3))
    }

    @Test func noteSeenSkipsACountWithoutChangingWhatIsSynced() {
        var mac = ClipboardEchoFilter(baselineChangeCount: 1)
        mac.didSend(a, changeCount: 1)
        mac.noteSeen(changeCount: 2)
        #expect(!mac.shouldRead(changeCount: 2))
        #expect(mac.synced == a && mac.syncedChangeCount == 1)
        // A rewrite of the synced content moves the synced count along with it.
        #expect(!send(&mac, a, changeCount: 3))
        #expect(mac.syncedChangeCount == 3)
    }
}
