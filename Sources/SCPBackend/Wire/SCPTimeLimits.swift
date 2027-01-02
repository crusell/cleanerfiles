import VFS

/// How long the server may be silent (protocols.md section 2.4).
package struct SCPTimeLimits: Sendable {
    package var reply: Duration = .seconds(30)
    package var dataStall: Duration = .seconds(60)
    /// Of an answer that comes only after work: `mv` to another volume copies the file, and the last bytes of an upload
    /// are still on their way when the channel has taken them.
    package var slowReply: Duration = .seconds(120)
    /// How long an abort after a cancellation waits for its clean-up, so that it returns within 1 s.
    package var abort: Duration = .milliseconds(500)

    package init() {}
}

/// Throws `timedOut` when `call` takes longer, and then cancels it, which ends a channel. The time in which the computer
/// sleeps does not count.
func within<T: Sendable>(_ limit: Duration, _ call: @escaping @Sendable () async throws -> T) async throws -> T {
    try await withThrowingTaskGroup(of: T.self) { group in
        group.addTask(operation: call)
        group.addTask {
            try await SuspendingClock().sleep(for: limit)
            throw VFSError.timedOut
        }
        defer { group.cancelAll() }
        guard let result = try await group.next() else { throw VFSError.cancelled }
        return result
    }
}
