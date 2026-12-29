import TestSupport
import Testing
import TransferEngine

@Suite(.tags(.unit))
struct Unit_Transfer_RetryPolicy {
    @Test(arguments: [0.75, 1, 1.25])
    func theDelayDoublesAndCarriesTheJitter(factor: Double) {
        let policy = RetryPolicy(jitter: { factor })
        for (attempts, seconds) in [(1, 1.0), (2, 2), (3, 4), (4, 8)] {
            #expect(policy.delay(after: attempts) == .seconds(seconds * factor), "after \(attempts)")
        }
        #expect(policy.delay(after: 5) == nil)
        #expect(policy.delay(after: 6) == nil)
    }

    @Test func theDelayIsAtMostThirtySeconds() {
        let policy = RetryPolicy(jitter: { 100 })
        #expect(policy.delay(after: 1) == .seconds(30))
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
