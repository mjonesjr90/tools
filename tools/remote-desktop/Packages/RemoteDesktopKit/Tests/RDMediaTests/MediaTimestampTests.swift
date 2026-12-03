import Testing
@testable import RDMedia

@Test func timestampSecondsRoundTrip() {
    let timestamp = MediaTimestamp(seconds: 1.5)
    #expect(timestamp.microseconds == 1_500_000)
    #expect(timestamp.seconds == 1.5)
    #expect(MediaTimestamp(microseconds: 1) < timestamp)
}
