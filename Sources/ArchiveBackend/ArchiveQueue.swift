import Dispatch
import Synchronization
import VFS

/// Runs calls that block for a long time, one after another and on no thread of the shared concurrency pool.
struct ArchiveQueue: Sendable {
    private let queue = DispatchQueue(label: "org.crusell.cleanerfiles.archive")

    /// A cancelled caller goes on at once with `VFSError.cancelled`. `work` that has started asks now and then whether
    /// its caller was cancelled, and then ends too.
    func run<T: Sendable>(
        _ work: @escaping @Sendable (_ isCancelled: @escaping @Sendable () -> Bool) throws -> T
    ) async throws -> T {
        let call = Call<T>()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                call.begin(continuation)
                queue.async {
                    if call.isCancelled { return }
                    call.end(with: Result { try work { call.isCancelled } })
                }
            }
        } onCancel: {
            call.cancel()
        }
    }

    /// Its caller goes on once, with what comes first: the result or the cancellation.
    private final class Call<T: Sendable>: Sendable {
        private struct State {
            var isCancelled = false
            var caller: CheckedContinuation<T, any Error>?
        }

        private let state = Mutex(State())

        var isCancelled: Bool { state.withLock { $0.isCancelled } }

        func begin(_ caller: CheckedContinuation<T, any Error>) {
            let isCancelled = state.withLock { state in
                if !state.isCancelled { state.caller = caller }
                return state.isCancelled
            }
            if isCancelled { caller.resume(throwing: VFSError.cancelled) }
        }

        func cancel() {
            state.withLock { $0.isCancelled = true }
            end(with: .failure(VFSError.cancelled))
        }

        func end(with result: Result<T, any Error>) {
            state.withLock { $0.caller.take() }?.resume(with: result)
        }
    }
}
