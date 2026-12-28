import Dispatch
import Synchronization
import VFS

/// Runs calls that block for a long time, one after another and on no thread of the shared concurrency pool.
struct ArchiveQueue: Sendable {
    private let queue = DispatchQueue(label: "org.crusell.cleanerfiles.archive")

    /// `work` asks now and then whether the calling task was cancelled, and throws `VFSError.cancelled` if so.
    func run<T: Sendable>(
        _ work: @escaping @Sendable (_ isCancelled: @escaping @Sendable () -> Bool) throws -> T
    ) async throws -> T {
        let isCancelled = Atomic(false)
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                queue.async {
                    continuation.resume(
                        with: Result {
                            if isCancelled.load(ordering: .relaxed) { throw VFSError.cancelled }
                            return try work { isCancelled.load(ordering: .relaxed) }
                        })
                }
            }
        } onCancel: {
            isCancelled.store(true, ordering: .relaxed)
        }
    }
}
