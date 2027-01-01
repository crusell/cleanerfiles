public struct DeadlineError: Error, CustomStringConvertible {
    let limit: Duration
    public var description: String { "Not finished after \(limit)" }
}

/// Runs `body` and throws `DeadlineError` when it takes longer than `limit`. Then `body` is cancelled and not waited for,
/// so that a body that ignores the cancellation cannot hang the test (so not a task group, which would wait for it).
public func withDeadline<T: Sendable>(
    _ limit: Duration, _ body: @escaping @Sendable () async throws -> T
) async throws -> T {
    // The first of the two tasks to finish the stream decides.
    let (results, continuation) = AsyncThrowingStream.makeStream(of: T.self)
    let work = Task {
        do {
            continuation.yield(try await body())
            continuation.finish()
        } catch {
            continuation.finish(throwing: error)
        }
    }
    let timer = Task {
        try await Task.sleep(for: limit)
        continuation.finish(throwing: DeadlineError(limit: limit))
    }
    defer {
        work.cancel()
        timer.cancel()
    }
    for try await result in results { return result }
    throw CancellationError()  // the caller itself was cancelled
}

/// Asks again and again until the condition holds or throws.
public func waitUntil(_ condition: @escaping @Sendable () async throws -> Bool) async throws {
    try await withDeadline(.seconds(30)) {
        while try await !condition() {
            try await Task.sleep(for: .milliseconds(10))
        }
    }
}
