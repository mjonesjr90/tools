import RDProtocol
import Testing
@testable import RDSession

@Suite struct ReconnectPolicyTests {
    @Test func aLostConnectionWalksTheDelaysAndRepeatsTheLast() {
        var policy = ReconnectPolicy()
        let reasons: [SessionEndReason] = [.connectionLost, .connectFailed("no route"), .timedOut, .connectionLost, .connectionLost, .connectionLost, .timedOut]
        let decisions = reasons.map { policy.next(after: $0, elapsed: .seconds(1)) }
        #expect(
            decisions == [
                .retry(after: .zero), .retry(after: .milliseconds(300)), .retry(after: .seconds(1)), .retry(after: .seconds(2)),
                .retry(after: .seconds(4)), .retry(after: .seconds(4)), .retry(after: .seconds(4)),
            ])
        #expect(policy.attempts == 7)
        // Streaming again: the next loss retries at once.
        policy.succeeded()
        #expect(policy.next(after: .connectionLost, elapsed: .zero) == .retry(after: .zero))
    }

    @Test(arguments: [
        SessionEndReason.stopped, .notPaired, .agentIdentityMismatch, .peerSaidBye(""), .peerSaidBye(Bye.replaced),
        .peerSaidBye("quitting"), .rejected(Reject(code: .unauthorized)), .rejected(Reject(code: .versionMismatch)),
        .rejected(Reject(code: .protocolError)), .rejected(Reject(code: Reject.Code(rawValue: "somethingNew"))),
    ])
    func someEndsAreFinal(reason: SessionEndReason) {
        var policy = ReconnectPolicy()
        #expect(policy.next(after: reason, elapsed: .zero) == .giveUp)
        #expect(policy.attempts == 0)
    }

    @Test func aBusyMacIsAskedAgainEveryFourSeconds() {
        var policy = ReconnectPolicy()
        #expect(policy.next(after: .connectionLost, elapsed: .zero) == .retry(after: .zero))
        for elapsed in [1, 5, 9] {
            #expect(policy.next(after: .rejected(Reject(code: .busy)), elapsed: .seconds(elapsed)) == .retry(after: .seconds(4)))
        }
        // A handshake that timed out locally is a lost connection, not a refusal.
        var other = ReconnectPolicy()
        #expect(other.next(after: .rejected(Reject(code: .timeout)), elapsed: .zero) == .retry(after: .zero))
    }

    @Test func itGivesUpWhenTheNextAttemptWouldStartAfterTheWindow() {
        var policy = ReconnectPolicy(delays: [.seconds(4)], window: .seconds(90))
        #expect(policy.next(after: .connectionLost, elapsed: .seconds(85)) == .retry(after: .seconds(4)))
        #expect(policy.next(after: .connectionLost, elapsed: .seconds(86)) == .giveUp)
        #expect(policy.next(after: .rejected(Reject(code: .busy)), elapsed: .seconds(90)) == .giveUp)
        #expect(policy.next(after: .connectionLost, elapsed: .seconds(500)) == .giveUp)
    }

    @Test func customDelays() {
        var policy = ReconnectPolicy(delays: [], window: .seconds(10))
        #expect(policy.next(after: .connectionLost, elapsed: .zero) == .retry(after: .seconds(1)))
        var quick = ReconnectPolicy(delays: [.milliseconds(50)], window: .seconds(1))
        quick.busyDelay = .milliseconds(100)
        #expect(quick.next(after: .rejected(Reject(code: .busy)), elapsed: .zero) == .retry(after: .milliseconds(100)))
        #expect(quick.next(after: .timedOut, elapsed: .milliseconds(900)) == .retry(after: .milliseconds(50)))
    }
}
