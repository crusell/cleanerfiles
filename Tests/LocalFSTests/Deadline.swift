#if canImport(Darwin)
    struct DeadlineError: Error, CustomStringConvertible {
        let limit: Duration
        var description: String { "Not finished after \(limit)" }
    }

    /// Runs `body` and throws `DeadlineError` when it takes longer than `limit`. Then `body` is cancelled and not waited
    /// for, so that a body that ignores the cancellation cannot hang the test.
    func withDeadline<T: Sendable>(
        _ limit: Duration, _ body: @escaping @Sendable () async throws -> T
    ) async throws -> T {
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
        for try await result in results {
            return result
        }
        throw CancellationError()
    }
#endif
