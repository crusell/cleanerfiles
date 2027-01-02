import Synchronization
import VFS

/// Says once that the server no longer accepts the login of a connection, for example because the session token of
/// temporary S3 keys has expired: every further request would fail the same way.
public final class LoginRefusal: Sendable {
    private struct State {
        var error: VFSError?
        var nextID = 0
        var waiting: [Int: CheckedContinuation<VFSError, Never>] = [:]
    }

    private let state = Mutex(State())

    public init() {}

    /// The first call counts.
    public func refuse(_ error: VFSError) {
        let waiting = state.withLock { state -> [CheckedContinuation<VFSError, Never>] in
            guard state.error == nil else { return [] }
            state.error = error
            defer { state.waiting = [:] }
            return Array(state.waiting.values)
        }
        for continuation in waiting { continuation.resume(returning: error) }
    }

    /// Returns the refusal when it comes, or `cancelled` when the task is cancelled first.
    public func wait() async -> VFSError {
        let id = state.withLock { state in
            state.nextID += 1
            return state.nextID
        }
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                let error: VFSError? = state.withLock { state in
                    if let error = state.error { return error }
                    if Task.isCancelled { return .cancelled }
                    state.waiting[id] = continuation
                    return nil
                }
                if let error { continuation.resume(returning: error) }
            }
        } onCancel: {
            state.withLock { $0.waiting.removeValue(forKey: id) }?.resume(returning: .cancelled)
        }
    }
}
