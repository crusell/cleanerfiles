import EngineProtocol
import VFS

/// The job requests that are answered with a payload. Those that are answered with `done`, such as `pause` and
/// `removeJobs`, go through `send(_:)`.
extension EngineClient {
    /// Cancelling the task gives `cancelled`, although the engine may have accepted the job. The app then learns of it
    /// from the first event of the job and from `jobs()`.
    public func submit(_ spec: JobSpec) async throws -> JobID {
        guard case .jobID(let id) = try await send(.submit(spec)) else { throw VFSError.wrongReply }
        return id
    }

    /// The download runs as a job with the id of the request. Cancelling the task ends it.
    public func fetchPreview(_ file: Location, id: RequestID) async throws -> CachedFile {
        guard case .cachedFile(let file) = try await send(.fetchToCache(file, purpose: .preview), id: id) else {
            throw VFSError.wrongReply
        }
        return file
    }

    /// The same for an edit copy, which the queue shows. See `Request.fetchToCache` for `discardingChanges`.
    public func fetchForEditing(_ file: Location, discardingChanges: Bool) async throws -> CachedFile {
        let request = Request.fetchToCache(file, purpose: .edit, discardingChanges: discardingChanges)
        guard case .cachedFile(let file) = try await send(request) else { throw VFSError.wrongReply }
        return file
    }

    /// Every job of the queue, in queue order (`listJobs`).
    public func jobs() async throws -> [Job] {
        guard case .jobs(let jobs) = try await send(.listJobs) else { throw VFSError.wrongReply }
        return jobs
    }

    /// 200 items to a page; the first page is 0.
    public func jobItems(of job: JobID, page: Int) async throws -> JobItemPage {
        guard case .jobItems(let items) = try await send(.jobItems(job, page: page)) else { throw VFSError.wrongReply }
        return items
    }

    /// Running totals and, as the last element, the total. Asks at once. Ending the stream early cancels the walk in the
    /// engine.
    public func measureTree(_ root: Location) -> AsyncThrowingStream<TreeSize, any Error> {
        do {
            return try currentSession().measureTree(root)
        } catch {
            return AsyncThrowingStream { $0.finish(throwing: error) }
        }
    }
}
