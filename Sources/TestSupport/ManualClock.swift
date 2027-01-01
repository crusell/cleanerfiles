import Synchronization

/// A clock that moves only when a test says so.
public final class ManualClock: Clock {
    public struct Instant: InstantProtocol {
        public fileprivate(set) var offset: Duration = .zero

        public func advanced(by duration: Duration) -> Instant { Instant(offset: offset + duration) }
        public func duration(to other: Instant) -> Duration { other.offset - offset }
        public static func < (first: Instant, second: Instant) -> Bool { first.offset < second.offset }
    }

    private struct Sleeper {
        let duration: Duration
        let deadline: Instant
        let continuation: CheckedContinuation<Void, any Error>
    }

    private struct State {
        var now = Instant()
        var lastID = 0
        var sleepers: [Int: Sleeper] = [:]
        var waiters: [Int: (count: Int, continuation: CheckedContinuation<Void, Never>)] = [:]
    }

    private let state = Mutex(State())

    public init() {}

    public var now: Instant { state.withLock { $0.now } }
    public var minimumResolution: Duration { .zero }
    public var sleeperCount: Int { state.withLock { $0.sleepers.count } }
    /// What those who sleep now asked for, shortest first.
    public var sleeps: [Duration] { state.withLock { $0.sleepers.values.map(\.duration).sorted() } }

    public func sleep(until deadline: Instant, tolerance: Duration?) async throws {
        let id = state.withLock { state in
            state.lastID += 1
            return state.lastID
        }
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
                state.withLock { state in
                    // Under the lock, because the handler below finds only a registered sleeper.
                    if Task.isCancelled {
                        continuation.resume(throwing: CancellationError())
                    } else if deadline <= state.now {
                        continuation.resume()
                    } else {
                        state.sleepers[id] = Sleeper(
                            duration: state.now.duration(to: deadline), deadline: deadline, continuation: continuation)
                        let count = state.sleepers.count
                        for waiter in state.waiters.values where waiter.count <= count {
                            waiter.continuation.resume()
                        }
                        state.waiters = state.waiters.filter { $0.value.count > count }
                    }
                }
            }
        } onCancel: {
            let sleeper = state.withLock { $0.sleepers.removeValue(forKey: id) }
            sleeper?.continuation.resume(throwing: CancellationError())
        }
    }

    /// Wakes every sleeper whose time has come, before it returns.
    public func advance(by duration: Duration) {
        wake { $0.now.advanced(by: duration) }
    }

    /// Advances to the earliest deadline and wakes every sleeper that has it. Does nothing if none sleeps.
    public func advanceToNextSleeper() {
        wake { state in state.sleepers.values.map(\.deadline).min() ?? state.now }
    }

    private func wake(at time: (State) -> Instant) {
        let due = state.withLock { state in
            state.now = time(state)
            let due = state.sleepers.filter { $0.value.deadline <= state.now }
            for id in due.keys {
                state.sleepers[id] = nil
            }
            // Those with the same deadline in the order in which they fell asleep.
            return due.sorted { ($0.value.deadline, $0.key) < ($1.value.deadline, $1.key) }
        }
        for (_, sleeper) in due {
            sleeper.continuation.resume()
        }
    }

    /// Returns once at least one task sleeps.
    public func waitForSleeper() async {
        await waitForSleepers(1)
    }

    /// Returns once at least `count` tasks sleep, or when the caller is cancelled.
    public func waitForSleepers(_ count: Int) async {
        let id = state.withLock { state in
            state.lastID += 1
            return state.lastID
        }
        await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                let goesOn = state.withLock { state in
                    // Under the lock, because the handler below finds only a registered waiter.
                    if Task.isCancelled || state.sleepers.count >= count { return true }
                    state.waiters[id] = (count, continuation)
                    return false
                }
                if goesOn {
                    continuation.resume()
                }
            }
        } onCancel: {
            let waiter = state.withLock { $0.waiters.removeValue(forKey: id) }
            waiter?.continuation.resume()
        }
    }
}
