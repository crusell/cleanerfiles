/// Speed and time left of one job (transfers.md section 12).
package struct ThroughputMeter: Sendable {
    private static let bucketMilliseconds: Int64 = 250
    private static let speedWindow: Duration = .seconds(5)
    private static let timeLeftWindow: Duration = .seconds(20)

    private let startedAt: Duration
    /// Oldest first, only those with bytes, and none older than `timeLeftWindow` before the newest.
    private var buckets: [(index: Int64, bytes: UInt64)] = []

    package init(startedAt: Duration) {
        self.startedAt = startedAt
    }

    /// Bytes that were streamed, also those that were sent again.
    package mutating func add(_ bytes: UInt64, at now: Duration) {
        // A time before the newest bucket counts into that one.
        let index = max(index(at: now), buckets.last?.index ?? 0)
        if let last = buckets.indices.last, buckets[last].index == index {
            let sum = buckets[last].bytes.addingReportingOverflow(bytes)
            buckets[last].bytes = sum.overflow ? .max : sum.partialValue
        } else {
            buckets.append((index, bytes))
            buckets.removeAll { $0.index <= index - Self.count(in: Self.timeLeftWindow) }
        }
    }

    /// The sum of the last 5 s divided by 5 s, or by the elapsed time during the first 5 s. Nil if no time has passed.
    package func bytesPerSecond(at now: Duration) -> Double? {
        average(over: Self.speedWindow, at: now)
    }

    /// Remaining bytes divided by the average speed of the last 20 s. Nil while totals are estimates, in the first
    /// 3 s, and when that speed is zero.
    package func secondsLeft(bytesLeft: UInt64, totalsAreEstimates: Bool, at now: Duration) -> Double? {
        guard !totalsAreEstimates, now - startedAt >= .seconds(3),
            let speed = average(over: Self.timeLeftWindow, at: now), speed > 0
        else { return nil }
        return Double(bytesLeft) / speed
    }

    private func average(over window: Duration, at now: Duration) -> Double? {
        let elapsed = now - startedAt
        guard elapsed > .zero else { return nil }
        let oldest = index(at: now) - Self.count(in: window)
        let sum = buckets.reduce(0.0) { $1.index > oldest ? $0 + Double($1.bytes) : $0 }
        return sum / (min(elapsed, window) / .seconds(1))
    }

    /// In whole numbers, so that a bucket starts exactly on its boundary. The limit keeps a huge time from trapping.
    private func index(at now: Duration) -> Int64 {
        let (seconds, attoseconds) = max(now - startedAt, .zero).components
        let milliseconds = min(seconds, Int64.max / 2_000) * 1_000 + attoseconds / 1_000_000_000_000_000
        return milliseconds / Self.bucketMilliseconds
    }

    private static func count(in window: Duration) -> Int64 {
        window.components.seconds * 1_000 / bucketMilliseconds
    }
}
