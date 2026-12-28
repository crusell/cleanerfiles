import Foundation
import Synchronization
import TransferEngine

/// Time that passes only when a test says so.
final class TestClock: Sendable {
    private struct Sleeper {
        let id: UUID
        let deadline: Duration
        let continuation: CheckedContinuation<Void, any Error>
    }

    private struct State {
        var now = Duration.zero
        /// In the order in which they fell asleep.
        var asleep: [Sleeper] = []
        var watchers: [(count: Int, continuation: CheckedContinuation<Void, Never>)] = []
    }

    private let state = Mutex(State())

    /// `date` starts at the reference date and passes with the same time.
    var clock: EngineClock {
        EngineClock(
            now: { self.state.withLock { $0.now } },
            sleep: { try await self.sleep($0) },
            date: { Date(timeIntervalSinceReferenceDate: self.state.withLock { $0.now } / .seconds(1)) })
    }

    func advance(by duration: Duration) {
        wake { $0.now + duration }
    }

    /// Returns when at least `count` calls are asleep.
    func sleepers(_ count: Int) async {
        await withCheckedContinuation { continuation in
            let enough = state.withLock { state in
                if state.asleep.count >= count { return true }
                state.watchers.append((count, continuation))
                return false
            }
            if enough { continuation.resume() }
        }
    }

    /// Advances to the earliest deadline and wakes every call that has it. Does nothing if no call is asleep.
    func advanceToNextSleeper() {
        wake { state in state.asleep.map(\.deadline).min() ?? state.now }
    }

    private func wake(at time: (State) -> Duration) {
        let due = state.withLock { state in
            state.now = time(state)
            let due = state.asleep.filter { $0.deadline <= state.now }
            state.asleep.removeAll { $0.deadline <= state.now }
            return due
        }
        // The sort is stable: calls with the same deadline wake in the order in which they fell asleep.
        for sleeper in due.sorted(by: { $0.deadline < $1.deadline }) { sleeper.continuation.resume() }
    }

    private func sleep(_ duration: Duration) async throws {
        let id = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
                fallAsleep(id, for: duration, continuation)
            }
        } onCancel: {
            let sleeper = state.withLock { state in
                state.asleep.firstIndex { $0.id == id }.map { state.asleep.remove(at: $0) }
            }
            sleeper?.continuation.resume(throwing: CancellationError())
        }
    }

    private func fallAsleep(_ id: UUID, for duration: Duration, _ continuation: CheckedContinuation<Void, any Error>) {
        var watchers: [CheckedContinuation<Void, Never>] = []
        let answer: Result<Void, any Error>? = state.withLock { state in
            // Looked at under the lock: a cancellation after this finds the sleeper.
            if Task.isCancelled { return .failure(CancellationError()) }
            if duration <= .zero { return .success(()) }
            state.asleep.append(Sleeper(id: id, deadline: state.now + duration, continuation: continuation))
            let count = state.asleep.count
            watchers = state.watchers.filter { $0.count <= count }.map(\.continuation)
            state.watchers.removeAll { $0.count <= count }
            return nil
        }
        if let answer { continuation.resume(with: answer) }
        for watcher in watchers { watcher.resume() }
    }
}
