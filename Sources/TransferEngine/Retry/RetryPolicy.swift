/// How often and after what wait a failed item is tried again (transfers.md section 8). Which errors are retried says
/// `VFSError.isRetryable`.
package struct RetryPolicy: Sendable {
    package static let maxAttempts = 5
    package static let progressThatResets: UInt64 = 8 * 1024 * 1024

    /// Nil: no watchdog.
    package var stallLimit: Duration?
    /// A factor between 0.75 and 1.25.
    package var jitter: @Sendable () -> Double

    package init(
        stallLimit: Duration? = .seconds(120),
        jitter: @escaping @Sendable () -> Double = { .random(in: 0.75...1.25) }
    ) {
        self.stallLimit = stallLimit
        self.jitter = jitter
    }

    /// The attempts made, after one more has failed that got `newBytes` further than any before it: 1 from 8 MiB on,
    /// else `earlier` + 1.
    package static func attempts(after earlier: Int, newBytes: UInt64) -> Int {
        newBytes >= progressThatResets ? 1 : earlier + 1
    }

    /// The wait before the next attempt when `attempts` have been made: 1, 2, 4, 8 s times jitter, at most 30 s. Nil if
    /// they are used up.
    package func delay(after attempts: Int) -> Duration? {
        guard attempts < Self.maxAttempts else { return nil }
        return min(.seconds(Double(1 << (attempts - 1)) * jitter()), .seconds(30))
    }
}
