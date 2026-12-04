import CoreGraphics
import Foundation
import RDInput
import RDProtocol
import RDTransport
import Synchronization
import Testing
@testable import RDSession

/// The local cursor end to end (docs/M4-DESIGN.md §5): shapes and 30 Hz reports from the agent's
/// `InputReceiver`, the cache and the predicted position in `ClientSession`.
@Suite struct CursorSessionTests {
    static let cursorHello = Hello(
        deviceName: "Test iPhone", deviceModel: "iPhone18,1", appVersion: "0.2",
        capabilities: Capabilities(
            maxVideoWidth: 2868, maxVideoHeight: 1320, maxFps: 60, features: ["datagrams", "input", "cursor"]))
    static let localStart = StartVideo(maxWidth: 1920, maxHeight: 1200, fps: 30, cursor: StartVideo.cursorLocal)

    private final class Flags: Sendable {
        private let values = Mutex<[Bool]>([])
        func append(_ value: Bool) { values.withLock { $0.append(value) } }
        var all: [Bool] { values.withLock { $0 } }
    }

    private struct Rig {
        let transport = InMemoryTransport()
        let sink = RecordingInputSink()
        let shapes: FakeCursorShapes
        let source = FakeVideoSource(displayPoints: (1512, 982))
        let harness: Harness
        let client: ClientSession
        let run: Task<SessionEndReason, Never>
        let log = EventLog()
        /// For every report that named a shape: whether the client had that shape by then.
        let shapeKnown = Flags()

        init(
            shapes: FakeCursorShapes? = FakeCursorShapes(FakeCursorShapes.image(1)), hello: Hello = CursorSessionTests.cursorHello,
            video: StartVideo? = CursorSessionTests.localStart, withSink: Bool = true
        ) async throws {
            self.shapes = shapes ?? FakeCursorShapes()
            harness = try await Harness.start(
                listenOn: transport, source: source, inputSink: withSink ? sink : nil, cursorShapes: shapes)
            let client = ClientSession(
                transport: transport, endpoint: harness.endpoint, configuration: Samples.client(hello: hello, video: video))
            self.client = client
            Task { [log, shapeKnown] in
                for await event in client.events {
                    if case .cursor(let report) = event, report.shapeID != 0 {
                        let known = client.cursorShape(report.shapeID) != nil
                        shapeKnown.append(known)
                    }
                    log.append(event)
                }
            }
            run = Task { await client.run() }
        }

        func streaming() async throws {
            try await eventually { [log] in log.isStreaming && log.cursors.first != nil }
        }

        var ack: HelloAck? {
            for case .state(.streaming(let ack, _)) in log.all { return ack }
            return nil
        }

        func finish() async throws {
            await client.stop()
            _ = try await within { await run.value }
            _ = try await within { try await harness.agentResult.value }
        }
    }

    @Test func theAgentAdvertisesTheCursorOnlyWithAShapeSourceAndInput() async throws {
        let with = try await Rig()
        try await with.streaming()
        #expect(with.ack?.capabilities.features.contains("cursor") == true)
        try await with.finish()

        let noShapes = try await Rig(shapes: nil)
        try await noShapes.streaming()
        #expect(noShapes.ack?.capabilities.features.contains("cursor") == false)
        // So the stream keeps the pointer in the picture, whatever the viewer asked for.
        #expect(await noShapes.source.startRequests.map(\.cursor) == [nil])
        #expect(!noShapes.client.isCursorLocal)
        try await noShapes.finish()

        let viewOnly = try await Rig(withSink: false)
        try await eventually { [log = viewOnly.log] in log.isStreaming }
        #expect(viewOnly.ack?.capabilities.features.contains("cursor") == false)
        #expect(await viewOnly.source.startRequests.map(\.cursor) == [nil])
        try await viewOnly.finish()
    }

    @Test func theViewerGetsTheShapeBeforeTheReportThatNamesIt() async throws {
        let rig = try await Rig()
        try await rig.streaming()
        #expect(await rig.source.startRequests.map(\.cursor) == ["local"])
        #expect(rig.client.isCursorLocal)
        try await eventually { [log = rig.log] in log.cursors.last?.shapeID == 1 }
        let image = FakeCursorShapes.image(1)
        #expect(
            rig.client.cursorShape(1)
                == CursorShape(id: 1, width: 32, height: 32, hotX: 4, hotY: 3, pixelsPerPoint: 2, png: image.png))
        #expect(rig.client.cursorShape(2) == nil)
        let first = try #require(rig.client.cursor)
        #expect(abs(first.x - 0.5) < 0.001 && abs(first.y - 0.5) < 0.001 && first.visible && first.shapeID == 1)

        // The Mac changes its pointer with no input from the viewer: the 30 Hz poll sees it.
        rig.shapes.image = FakeCursorShapes.image(2)
        try await eventually { [log = rig.log] in log.cursors.last?.shapeID == 2 }
        #expect(rig.client.cursorShape(2)?.png == FakeCursorShapes.image(2).png)
        // Back to the first: the same ID as before.
        rig.shapes.image = FakeCursorShapes.image(1)
        try await eventually { [log = rig.log] in log.cursors.last?.shapeID == 1 }
        // Unknown, or too large to send: the arrow.
        rig.shapes.image = FakeCursorShapes.image(3, bytes: InputCodec.maxShapeBytes + 1)
        try await eventually { [log = rig.log] in log.cursors.last?.shapeID == 0 }
        rig.shapes.image = nil
        rig.sink.cursor = CGPoint(x: 0, y: 0)
        try await eventually { [log = rig.log] in log.cursors.last?.x == 0 }
        #expect(rig.log.cursors.last?.shapeID == 0)

        let known = rig.shapeKnown.all
        #expect(!known.isEmpty && known.allSatisfy { $0 })
        try await rig.finish()
    }

    @Test func thePointerFollowsTheFingerWithoutWaitingForTheAgent() async throws {
        let rig = try await Rig()
        try await rig.streaming()
        try await eventually { rig.client.cursor != nil }
        // Queued this instant: nothing has reached the agent, the position is already there.
        rig.client.sendInput(.moveRelative(dx: 151.2, dy: 98.2))
        let predicted = try #require(rig.client.cursor)
        #expect(abs(predicted.x - 0.6) < 0.001 && abs(predicted.y - 0.6) < 0.001)
        // And it stays there while the move is sent, applied and acknowledged.
        for _ in 0..<50 {
            let now = try #require(rig.client.cursor)
            #expect(abs(now.x - 0.6) < 0.001 && abs(now.y - 0.6) < 0.001)
            try await Task.sleep(for: .milliseconds(2))
        }
        try await eventually { [log = rig.log] in log.cursors.last?.ackSeq == 1 }
        let settled = try #require(rig.client.cursor)
        #expect(abs(settled.x - 0.6) < 0.001 && abs(settled.y - 0.6) < 0.001)

        // A touch: the pointer is where the finger is.
        rig.client.sendInput(.moveAbsolute(epoch: 0, x: 65535, y: 0))
        #expect(rig.client.cursor?.x == 1 && rig.client.cursor?.y == 0)
        try await rig.finish()
    }

    @Test func anOlderViewerGetsNoShapesAndThePointerInThePicture() async throws {
        // Lists "input" but not "cursor", like the M3 app; even if it asked for a local cursor.
        let rig = try await Rig(hello: Samples.inputHello)
        try await rig.streaming()
        #expect(await rig.source.startRequests.map(\.cursor) == [nil])
        #expect(!rig.client.isCursorLocal)
        rig.client.sendInput(.moveRelative(dx: 10, dy: 10))
        try await eventually { [log = rig.log] in log.cursors.last?.ackSeq == 1 }
        try await Task.sleep(for: .milliseconds(100))
        #expect(rig.log.cursors.allSatisfy { $0.shapeID == 0 })
        #expect(rig.client.cursorShape(1) == nil)
        // The shape source is not even asked.
        #expect(rig.shapes.calls == 0)
        try await rig.finish()
    }

    @Test func aViewerThatDidNotAskDrawsNoPointer() async throws {
        let rig = try await Rig(video: Samples.start)
        try await rig.streaming()
        #expect(await rig.source.startRequests.map(\.cursor) == [nil])
        #expect(!rig.client.isCursorLocal)
        rig.client.sendInput(.moveRelative(dx: 10, dy: 10))
        try await eventually { [log = rig.log] in log.cursors.last?.ackSeq == 1 }
        #expect(rig.log.cursors.allSatisfy { $0.shapeID == 0 })
        #expect(rig.shapes.calls == 0)
        // It still gets the predicted position (for its own use), as an M3 stream does.
        #expect(rig.client.cursor != nil)
        try await rig.finish()
    }

    @Test func stoppingVideoEndsLocalCursorMode() async throws {
        let rig = try await Rig()
        try await rig.streaming()
        try await eventually { [log = rig.log] in log.cursors.last?.shapeID == 1 }
        await rig.client.stopVideo()
        try await eventually { await rig.source.stopCount == 1 }
        #expect(!rig.client.isCursorLocal)
        // The agent stops asking for the pointer's shape.
        try await Task.sleep(for: .milliseconds(100))
        let calls = rig.shapes.calls
        try await Task.sleep(for: .milliseconds(150))
        #expect(rig.shapes.calls - calls <= 1)
        // And resumes with the next stream.
        await rig.client.requestVideo(Self.localStart)
        try await eventually { rig.client.isCursorLocal }
        try await eventually { [shapes = rig.shapes] in shapes.calls > calls + 2 }
        try await rig.finish()
    }

    // MARK: The ID table

    @Test func theShapeTableReusesTheIDNotSeenForTheLongestTime() throws {
        var table = InputReceiver.ShapeTable()
        for index in 1...32 {
            let found = table.id(for: FakeCursorShapes.image(index))
            let entry = try #require(found)
            #expect(entry.id == UInt16(index) && entry.new?.id == UInt16(index))
        }
        // Known images: the same IDs, nothing to send.
        for index in [5, 1, 32] {
            let found = table.id(for: FakeCursorShapes.image(index))
            let entry = try #require(found)
            #expect(entry.id == UInt16(index) && entry.new == nil)
        }
        // The 33rd takes the place of image 2 (1 was just used), and is sent under its ID.
        let third = table.id(for: FakeCursorShapes.image(33))
        let next = try #require(third)
        #expect(next.id == 2 && next.new?.png == FakeCursorShapes.image(33).png)
        // Image 2 comes back as a new image, in place of image 3.
        let second = table.id(for: FakeCursorShapes.image(2))
        let back = try #require(second)
        #expect(back.id == 3 && back.new != nil)
        // An image that cannot be sent takes no place.
        let tooLarge = table.id(for: FakeCursorShapes.image(40, bytes: InputCodec.maxShapeBytes + 1))
        #expect(tooLarge == nil)
        var empty = FakeCursorShapes.image(41)
        empty.png = Data()
        let none = table.id(for: empty)
        #expect(none == nil)
        let still = table.id(for: FakeCursorShapes.image(33))
        #expect(still?.id == 2 && still?.new == nil)
    }
}
