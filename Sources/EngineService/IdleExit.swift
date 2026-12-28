import Synchronization

/// Calls `onIdle` once, when the last session has been gone for `grace`. Does nothing before the first session.
///
/// `onIdle` runs inside the lock. A session that opens at that moment therefore either stops the exit, or waits in
/// `sessionOpened` until the process is gone, so that its app sees an interruption and never a half-served session.
/// `onIdle` must not call this object.
final class IdleExit: Sendable {
    private struct State {
        var sessions = 0
        var exit: Task<Void, Never>?
        var hasFired = false
    }

    private let grace: Duration
    private let onIdle: @Sendable () -> Void
    private let state = Mutex(State())

    init(grace: Duration = .seconds(2), onIdle: @escaping @Sendable () -> Void) {
        self.grace = grace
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
                self.state.withLock { state in
                    // `sessionOpened` cancels inside the same lock.
                    guard !Task.isCancelled else { return }
                    state.hasFired = true
                    onIdle()
                }
            }
        }
    }
}
