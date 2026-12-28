import Dispatch

/// Runs calls that can block for as long as a privacy prompt stays open. They must hold neither an actor nor a thread
/// of the shared concurrency pool.
struct BlockingQueue: Sendable {
    private let queue = DispatchQueue(label: "org.crusell.cleanerfiles.localfs", attributes: .concurrent)

    func submit(_ work: @escaping @Sendable () -> Void) {
        queue.async(execute: work)
    }

    func run<T: Sendable>(_ work: @escaping @Sendable () throws -> T) async throws -> T {
        try await withCheckedThrowingContinuation { continuation in
            submit { continuation.resume(with: Result(catching: work)) }
        }
    }
}
