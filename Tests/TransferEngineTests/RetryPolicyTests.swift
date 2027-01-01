import TestSupport
import Testing
import TransferEngine
import VFS

@Suite(.tags(.unit))
struct Unit_Transfer_RetryPolicy {
    @Test(arguments: [0.75, 1, 1.25])
    func theDelayDoublesAndCarriesTheJitter(factor: Double) {
        let policy = RetryPolicy(jitter: { factor })
        for (attempts, seconds) in [(1, 1.0), (2, 2), (3, 4), (4, 8)] {
            #expect(policy.delay(after: attempts, nil) == .seconds(seconds * factor), "after \(attempts)")
        }
        #expect(policy.delay(after: 5, nil) == nil)
        #expect(policy.delay(after: 6, nil) == nil)
    }

    @Test func theDelayIsAtMostThirtySeconds() {
        let policy = RetryPolicy(jitter: { 100 })
        #expect(policy.delay(after: 1, nil) == .seconds(30))
    }

    /// Whatever the jitter, the server is not asked before the time that it stated.
    @Test(arguments: [0.75, 1, 1.25])
    func aStatedWaitComesOnTopOfTheOwn(factor: Double) {
        let policy = RetryPolicy(jitter: { factor })
        for (attempts, own) in [(1, 1.0), (2, 2), (3, 4), (4, 8)] {
            for (stated, counted) in [(0, 0.0), (2, 2), (300, 300), (301, 300), (.max, 300), (-5, 0), (.min, 0)] {
                #expect(
                    policy.delay(after: attempts, .serverBusy(retryAfter: stated)) == .seconds(own * factor + counted),
                    "\(stated) s after \(attempts)")
            }
            #expect(policy.delay(after: attempts, .serverBusy()) == .seconds(own * factor))
            #expect(policy.delay(after: attempts, .timedOut) == .seconds(own * factor))
        }
        #expect(policy.delay(after: 5, .serverBusy(retryAfter: 2)) == nil)
    }

    @Test func progressOfEightMebibytesStartsTheCountAgain() {
        let eight: UInt64 = 8 * 1024 * 1024
        #expect(RetryPolicy.progressThatResets == eight)
        #expect(RetryPolicy.attempts(after: 0, newBytes: 0) == 1)
        #expect(RetryPolicy.attempts(after: 3, newBytes: eight - 1) == 4)
        #expect(RetryPolicy.attempts(after: 3, newBytes: eight) == 1)
        #expect(RetryPolicy.attempts(after: 4, newBytes: .max) == 1)
    }

    @Test func theDefaultsAreAsDocumented() {
        let policy = RetryPolicy()
        #expect(RetryPolicy.maxAttempts == 5)
        #expect(policy.stallLimit == .seconds(120))
        #expect(RetryPolicy(stallLimit: nil).stallLimit == nil)
        for _ in 0..<1000 {
            #expect((0.75...1.25).contains(policy.jitter()))
        }
    }
}
