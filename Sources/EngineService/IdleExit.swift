import Synchronization

/// Calls `onIdle` once, when the last session has been gone for `grace`, nothing is being transferred any more, and the
/// transfer queue and then the connections have ended. Does nothing before the first session.
///
/// A session is never half served. One that opens before `beginShutdown` finds the queue untouched. One that opens after
/// it stops the exit, and its `hello` finds that the queue is ending, opens another and allows connections again. For
/// this, `beginShutdown` runs inside the lock: it only notes the end and returns at once. `onIdle` runs inside the lock
/// too, so a session that opens at that moment waits in `sessionOpened` until the process is gone, and its app sees an
/// interruption. Neither may call this object.
final class IdleExit: Sendable {
    private struct State {
        var sessions = 0
        var exit: Task<Void, Never>?
        var hasFired = false
    }

    private let grace: Duration
    private let isWorking: @Sendable () async -> Bool
    private let beginShutdown: @Sendable () -> Task<Void, Never>
    private let onIdle: @Sendable () -> Void
    private let state = Mutex(State())

    /// The task of `beginShutdown` returns when nothing can write any more and no connection is open.
    init(
        grace: Duration = .seconds(2), isWorking: @escaping @Sendable () async -> Bool,
        beginShutdown: @escaping @Sendable () -> Task<Void, Never>, onIdle: @escaping @Sendable () -> Void
    ) {
        self.grace = grace
        self.isWorking = isWorking
        self.beginShutdown = beginShutdown
        self.onIdle = onIdle
    }

    func sessionOpened() {
        state.withLock { state in
            state.sessions += 1
            state.exit?.cancel()
            state.exit = nil
        }
    }

    func sessionClosed() {
        state.withLock { state in
            state.sessions -= 1
            guard state.sessions == 0, !state.hasFired else { return }
            state.exit = Task { [self] in
                try? await Task.sleep(for: grace)
                while !Task.isCancelled, await isWorking() { try? await Task.sleep(for: .milliseconds(200)) }
                // `sessionOpened` cancels inside the same lock.
                let shutdown = self.state.withLock { _ in Task.isCancelled ? nil : beginShutdown() }
                await shutdown?.value
                self.state.withLock { state in
                    guard !Task.isCancelled else { return }
                    state.hasFired = true
                    onIdle()
                }
            }
        }
    }
}
