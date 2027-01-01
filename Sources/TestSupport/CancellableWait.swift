import Synchronization

/// Waits until somebody calls `resume` on the `Waiter` that `body` gets. When the task is cancelled, before or during
/// the wait, it returns `cancelled` at once, so that a test which waits in vain ends with its time limit.
package func cancellableWait<Value: Sendable>(
    cancelled: Value, isolation: isolated (any Actor)? = #isolation, _ body: (Waiter<Value>) -> Void
) async -> Value {
    let waiter = Waiter<Value>()
    return await withTaskCancellationHandler {
        await withCheckedContinuation { continuation in
            waiter.start(continuation)
            body(waiter)
        }
    } onCancel: {
        waiter.cancel(cancelled)
    }
}

package final class Waiter<Value: Sendable>: Sendable {
    private struct State {
        var continuation: CheckedContinuation<Value, Never>?
        /// Of a cancel that came before the continuation.
        var early: Value?
        var wasResumed = false
    }

    private let state = Mutex(State())

    fileprivate init() {}

    /// Returns false when the wait was cancelled before. Traps on the second call, as a continuation does.
    @discardableResult
    package func resume(returning value: Value) -> Bool {
        let continuation = state.withLock { state in
            precondition(!state.wasResumed, "A waiter was resumed twice")
            state.wasResumed = true
            defer { state.continuation = nil }
            return state.continuation
        }
        continuation?.resume(returning: value)
        return continuation != nil
    }

    fileprivate func start(_ continuation: CheckedContinuation<Value, Never>) {
        let early = state.withLock { state in
            if state.early == nil { state.continuation = continuation }
            return state.early
        }
        if let early { continuation.resume(returning: early) }
    }

    fileprivate func cancel(_ value: Value) {
        let continuation = state.withLock { state in
            state.early = value
            defer { state.continuation = nil }
            return state.continuation
        }
        continuation?.resume(returning: value)
    }
}

extension Waiter<Void> {
    @discardableResult
    package func resume() -> Bool { resume(returning: ()) }
}

/// Lets a few callers go on at a time, in the order in which they asked.
package actor Turns {
    private var free: Int
    private var waiting: [Waiter<Bool>] = []

    package init(_ count: Int) { free = count }

    /// Throws when the task is cancelled before its turn comes. Otherwise call `giveBack()` later.
    package func take() async throws {
        if free > 0 {
            free -= 1
        } else if await !cancellableWait(cancelled: false, { waiting.append($0) }) {
            throw CancellationError()
        }
    }

    package func giveBack() {
        while !waiting.isEmpty {
            if waiting.removeFirst().resume(returning: true) { return }
        }
        free += 1
    }
}
