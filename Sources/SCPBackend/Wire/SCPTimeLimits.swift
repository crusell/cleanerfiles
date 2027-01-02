import VFS

/// How long the server may be silent (protocols.md section 2.4). A connection that is gone is noticed by the keep-alive of
/// `ssh`, so the long ones are for a server that lives and never answers.
package struct SCPTimeLimits: Sendable {
    package var reply: Duration = .seconds(30)
    package var dataStall: Duration = .seconds(60)
    /// Of a listing, because `ls` prints only when it has read the whole folder, and of the removal of a large file.
    package var slowReply: Duration = .seconds(120)
    /// Of the answer to the end of an upload: about 2 MiB can still be on their way when the channel has taken them.
    package var lastAnswer: Duration = .seconds(600)
    /// `mv` to another volume copies the file and prints nothing meanwhile. A retry would meet the first one at work.
    package var move: Duration = .seconds(24 * 60 * 60)
    /// Of the clean-up of an abort after a failure, which holds up the next attempt.
    package var cleanUp: Duration = .seconds(10)
    /// The same once the caller is cancelled, so that the abort returns within 1 s.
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
