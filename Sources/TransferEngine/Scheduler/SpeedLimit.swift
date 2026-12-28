import Synchronization

/// The global speed limit (transfers.md section 4.4): a token bucket that holds at most one second of tokens and is
/// shared by all callers. It starts empty.
///
/// Each caller reserves its bytes when it asks, so callers are served in that order and a chunk may be larger than
/// the bucket.
package final class SpeedLimit: Sendable {
    private struct State {
        /// Bytes per second; nil without a limit.
        var rate: Double?
        /// The tokens saved up, less everything reserved: negative while callers wait.
        var balance = 0.0
        var refilledAt: Duration
        /// In the order in which they asked.
        var waiting: [(ticket: UInt64, count: Double)] = []
        var nextTicket: UInt64 = 0

        mutating func refill(at now: Duration) {
            if let rate { balance = min(balance + rate * ((now - refilledAt) / .seconds(1)), rate) }
            refilledAt = now
        }

        mutating func setRate(_ newRate: Double?, at now: Duration) {
            refill(at: now)
            rate = newRate
            if let newRate {
                balance = min(balance, newRate)
            } else {
                // Lets everyone go.
                balance = 0
                waiting = []
            }
        }

        /// Nil without a limit.
        mutating func reserve(_ count: Int, at now: Duration) -> UInt64? {
            guard rate != nil else { return nil }
            refill(at: now)
            balance -= Double(count)
            nextTicket += 1
            waiting.append((nextTicket, Double(count)))
            return nextTicket
        }

        /// How long to sleep before looking again; nil when the caller may go.
        mutating func wait(for ticket: UInt64, at now: Duration) -> Duration? {
            refill(at: now)
            // Without its reservation, the caller was let go by a change to no limit.
            guard let rate, let index = waiting.firstIndex(where: { $0.ticket == ticket }) else { return nil }
            let reservedLater = waiting[(index + 1)...].reduce(0) { $0 + $1.count }
            let missing = -(balance + reservedLater)
            // Half a byte: rounding must not cause another sleep.
            if missing < 0.5 {
                waiting.remove(at: index)
                return nil
            }
            return .seconds(min(max(missing / rate, 0.000_001), 1))
        }

        mutating func giveBack(_ ticket: UInt64) {
            guard let index = waiting.firstIndex(where: { $0.ticket == ticket }) else { return }
            balance += waiting.remove(at: index).count
        }
    }

    private let clock: EngineClock
    private let state: Mutex<State>

    /// Nil means no limit; 0 counts as 1 byte per second.
    package init(bytesPerSecond: UInt64?, clock: EngineClock) {
        self.clock = clock
        state = Mutex(State(rate: Self.rate(bytesPerSecond), refilledAt: clock.now()))
    }

    /// Takes effect within 1 s for callers that wait already.
    package func set(_ bytesPerSecond: UInt64?) {
        state.withLock { $0.setRate(Self.rate(bytesPerSecond), at: clock.now()) }
    }

    /// Returns when `count` bytes may be written. If it throws, they are given back.
    package func take(_ count: Int) async throws {
        try await take(count, check: {})
    }

    /// `check` runs at least once a second during the wait, and after it; what it throws ends the wait.
    func take(_ count: Int, check: @Sendable () throws -> Void) async throws {
        try Task.checkCancellation()
        guard let ticket = state.withLock({ $0.reserve(count, at: clock.now()) }) else { return }
        do {
            while let pause = state.withLock({ $0.wait(for: ticket, at: clock.now()) }) {
                try await clock.sleep(pause)
                try check()
            }
        } catch {
            state.withLock { $0.giveBack(ticket) }
            throw error
        }
    }

    private static func rate(_ bytesPerSecond: UInt64?) -> Double? {
        bytesPerSecond.map { max(Double($0), 1) }
    }
}
