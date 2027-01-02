import EngineClient
import EngineProtocol
import Synchronization
import VFS

@testable import AppCore

/// An engine whose answers the test writes. It records every request, and each waits until the test answers it.
@MainActor
final class JobEngineDouble {
    /// A request that waits for its answer.
    @MainActor
    final class Call {
        let request: Request
        private var continuation: CheckedContinuation<Reply, any Error>?

        fileprivate init(_ request: Request, _ continuation: CheckedContinuation<Reply, any Error>) {
            self.request = request
            self.continuation = continuation
        }

        func reply(_ reply: Reply) { continuation.take()?.resume(returning: reply) }
        func fail(_ error: VFSError) { continuation.take()?.resume(throwing: error) }
    }

    /// A comparison that runs until the test ends it. It sends no answer by itself.
    struct Comparison {
        let id = RequestID()
        let spec: SyncSpec
        fileprivate let continuation: AsyncThrowingStream<SyncCompareUpdate, any Error>.Continuation

        func progress(_ items: Int, _ path: VFSPath = .root) {
            continuation.yield(
                .progress(SyncCompareProgress(requestID: id, itemsCompared: items, currentPath: path)))
        }

        func finish(_ plan: SyncPlan) {
            continuation.yield(.plan(plan))
            continuation.finish()
        }

        /// The plan has come, and the end of the stream has not.
        func send(_ plan: SyncPlan) { continuation.yield(.plan(plan)) }

        func fail(_ error: VFSError) { continuation.finish(throwing: error) }
    }

    nonisolated static let running = EngineStatus.running(HelloReply(processID: 1))

    private(set) var requests: [Request] = []
    private var waiting: [Call] = []
    private var comparisons: [Comparison] = []
    private(set) var renewals = 0
    private(set) var relaunches = 0
    private nonisolated let currentStatus = Mutex(JobEngineDouble.running)

    nonisolated var status: EngineStatus {
        get { currentStatus.withLock { $0 } }
        set { currentStatus.withLock { $0 = newValue } }
    }

    var engine: JobEngine {
        JobEngine(
            send: { try await self.send($0) }, status: { self.status },
            renewSession: { MainActor.assumeIsolated { self.renewals += 1 } },
            allowRelaunch: { MainActor.assumeIsolated { self.relaunches += 1 } },
            syncCompare: { spec in MainActor.assumeIsolated { self.compare(spec) } })
    }

    var listings: Int { requests.count { $0 == .listJobs } }

    /// Every answer to a conflict that has been sent.
    var resolutions: [ConflictResolution] {
        requests.compactMap { if case .resolveConflict(let resolution) = $0 { resolution } else { nil } }
    }

    /// Waits for a submit, whatever it asks for.
    func nextSubmit() async throws -> Call {
        try await next(where: { if case .submit = $0 { true } else { false } })
    }

    /// Waits for an answer to a conflict, whatever it says.
    func nextResolution() async throws -> Call {
        try await next(where: { if case .resolveConflict = $0 { true } else { false } })
    }

    /// Records `cancelRequest` only when the reader drops the stream before it has ended.
    private func compare(_ spec: SyncSpec) -> AsyncThrowingStream<SyncCompareUpdate, any Error> {
        requests.append(.syncCompare(spec))
        let (stream, continuation) = AsyncThrowingStream.makeStream(of: SyncCompareUpdate.self)
        let comparison = Comparison(spec: spec, continuation: continuation)
        continuation.onTermination = { [id = comparison.id] termination in
            guard case .cancelled = termination else { return }
            Task { @MainActor in self.requests.append(.cancelRequest(id)) }
        }
        comparisons.append(comparison)
        return stream
    }

    /// Waits for the next comparison, which the test then has to end.
    func nextComparison() async throws -> Comparison {
        try await until { !self.comparisons.isEmpty }
        return comparisons.removeFirst()
    }

    private func send(_ request: Request) async throws -> Reply {
        requests.append(request)
        return try await withCheckedThrowingContinuation { continuation in
            let call = Call(request, continuation)
            waiting.append(call)
            // Without this a request that no test expects would hang the run.
            Task {
                try? await Task.sleep(for: .seconds(20))
                call.fail(.cancelled)
            }
        }
    }

    /// Waits for the request, which the test then has to answer.
    func next(_ request: Request) async throws -> Call {
        try await next(where: { $0 == request })
    }

    private func next(where matches: (Request) -> Bool) async throws -> Call {
        try await until { self.waiting.contains { matches($0.request) } }
        return waiting.remove(at: waiting.firstIndex { matches($0.request) }!)
    }

    /// Time for everything that is under way to arrive, before a test says that nothing came.
    func settle() async throws {
        for _ in 0..<5 {
            try await Task.sleep(for: .milliseconds(5))
            await mainActorTurns()
        }
    }
}

struct NotMet: Error {}

/// Asks again and again until the condition holds.
@MainActor func until(_ condition: () -> Bool) async throws {
    for _ in 0..<5000 {
        if condition() { return }
        try await Task.sleep(for: .milliseconds(1))
    }
    throw NotMet()
}
