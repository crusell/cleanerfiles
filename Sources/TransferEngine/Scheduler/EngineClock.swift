import Foundation

/// The time as the engine sees it. Tests replace it.
package struct EngineClock: Sendable {
    /// Monotonic, from any origin.
    package var now: @Sendable () -> Duration
    /// Throws `CancellationError` when the task is cancelled.
    package var sleep: @Sendable (Duration) async throws -> Void
    /// The time of day, for `createdAt` and the like.
    package var date: @Sendable () -> Date

    package init(
        now: @escaping @Sendable () -> Duration,
        sleep: @escaping @Sendable (Duration) async throws -> Void,
        date: @escaping @Sendable () -> Date
    ) {
        self.now = now
        self.sleep = sleep
        self.date = date
    }

    package static let system: EngineClock = {
        let origin = ContinuousClock.now
        return EngineClock(
            now: { origin.duration(to: .now) },
            sleep: { try await Task.sleep(for: $0, clock: .continuous) },
            date: { Date() })
    }()
}
